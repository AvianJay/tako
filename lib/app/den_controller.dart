import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:flutter/widgets.dart';

import '../core/chat/conversation.dart';
import '../core/den/codeaw.dart';
import '../core/den/codeaw_receipts.dart';
import '../core/den/den_account.dart';
import '../core/den/den_client.dart';
import '../core/den/den_run_live.dart';
import '../core/den/sync_engine.dart';
import '../core/providers/provider_config.dart';
import '../core/util/json.dart';
import '../data/sync_store.dart';
import 'app_controller.dart';

/// Signing in to a Den, the provider for its model gateway, and keeping the
/// app database in sync with the account. Runs only in the foreground engine.
final class DenController extends ChangeNotifier {
  DenController(
    this.app, {
    DenClient Function(Uri server, String? token)? clientFactory,
  }) : _clientFactory =
           clientFactory ??
           ((server, token) => DenClient(server, token: token));

  final AppController app;
  final DenClient Function(Uri server, String? token) _clientFactory;
  late final SyncStore store = SyncStore(app.database);

  DenAccount? account;
  SyncStatus status = const SyncStatus();
  SyncEngine? _engine;
  StreamSubscription<void>? _tableUpdates;
  AppLifecycleListener? _lifecycle;
  bool _wasGenerating = false;
  bool _disposed = false;

  /// Whether chats with the Den's models are answered on the server. Kept on
  /// this device only.
  static const cloudKey = 'den.cloud';
  bool cloudPreferred = true;

  /// The server's public information, read whenever the event stream
  /// connects.
  DenInfo? info;

  /// Runs queued or going on the server, by conversation.
  final runs = <String, DenRun>{};
  List<DenConnector> connectors = const [];
  DenRunLive? _live;
  int _shownRevision = -1;
  Timer? _settleTimer;
  final _finished = StreamController<DenRun>.broadcast();

  /// Runs this device saw end, for a notice when another chat is open.
  Stream<DenRun> get finishedRuns => _finished.stream;

  bool get connected => account != null;

  /// Only show the opt-in surface on a compatible, secure Den. The panel
  /// gets no ambient sync client and can never invoke an agent or gateway.
  CodeawApi? get codeaw {
    final server = account?.server;
    if (server == null ||
        server.host.isEmpty ||
        server.hasFragment ||
        server.hasQuery ||
        server.userInfo.isNotEmpty ||
        info?.features.contains('codeaw-readonly-v1') != true) {
      return null;
    }
    if (server.scheme != 'https' &&
        !(server.scheme == 'http' &&
            const {'127.0.0.1', '::1'}.contains(server.host))) {
      return null;
    }
    return _engine?.client;
  }

  /// The server can answer chats itself and this account may ask it to.
  bool get cloudAvailable =>
      account != null &&
      (info?.features.contains('runs') ?? false) &&
      account!.user.mayRunInCloud;

  bool get answersOnServer => cloudAvailable && cloudPreferred;

  bool runningIn(String? conversationId) =>
      runs[conversationId]?.active ?? false;

  static String get deviceName => 'Tako · ${_platform()}';

  static String _platform() => Platform.isIOS
      ? 'iOS'
      : Platform.isAndroid
      ? 'Android'
      : Platform.operatingSystem;

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  /// Resumes a saved session. Never throws: the app starts without Den when
  /// its settings or secure storage cannot be read.
  Future<void> initialize() async {
    try {
      final stored = DenAccount.fromJson(
        tryDecodeObject(
          await app.settings.getString(DenAccount.settingsKey) ?? '',
        ),
      );
      if (stored == null) return;
      final token = await app.services.readSecret(DenAccount.tokenKey);
      if (_disposed || token == null || token.isEmpty) return;
      cloudPreferred = await app.settings.getString(cloudKey) != 'off';
      account = stored;
      _start(token);
      _emit();
    } on Object {
      account = null;
    }
  }

  /// Runs [action] with a client of its own, closed afterwards.
  Future<T> _once<T>(
    Uri server,
    String? token,
    Future<T> Function(DenClient client) action,
  ) async {
    final client = _clientFactory(server, token);
    try {
      return await action(client);
    } finally {
      client.close();
    }
  }

  /// Reads a server's public information, to show its sign-in options.
  Future<DenInfo> probe(Uri server) =>
      _once(server, null, (client) => client.info());

  Future<void> signInWithPassword(
    Uri server,
    String username,
    String password,
  ) async => _complete(
    server,
    await _once(
      server,
      null,
      (client) => client.login(username, password, deviceName),
    ),
  );

  Future<void> register(
    Uri server,
    String username,
    String password, {
    String? inviteCode,
  }) async => _complete(
    server,
    await _once(
      server,
      null,
      (client) => client.register(
        username,
        password,
        deviceName,
        inviteCode: inviteCode,
      ),
    ),
  );

  Future<void> claimPairCode(Uri server, String code) async => _complete(
    server,
    await _once(
      server,
      null,
      (client) => client.claimPairCode(code, deviceName),
    ),
  );

  Future<DenDeviceLogin> startBrowserSignIn(Uri server) => _once(
    server,
    null,
    (client) => client.startDeviceLogin(deviceName, platform: _platform()),
  );

  /// The page to open for [login]: the server's confirmation page, or an
  /// OAuth provider's sign-in that continues to it.
  Uri browserUrl(DenDeviceLogin login, {String? oauthProviderId}) =>
      oauthProviderId == null
      ? login.verificationUrl
      : login.oauthStart(oauthProviderId);

  /// Polls until the user approves [login] in the browser. Returns false when
  /// [cancelled] completes first.
  Future<bool> finishBrowserSignIn(
    Uri server,
    DenDeviceLogin login, {
    required Future<void> cancelled,
  }) async {
    var stop = false;
    unawaited(cancelled.then((_) => stop = true));
    final deadline = DateTime.now().add(login.expiresIn);
    final session = await _once(server, null, (client) async {
      while (!stop && DateTime.now().isBefore(deadline)) {
        final waited = Completer<void>();
        final timer = Timer(login.interval, waited.complete);
        await Future.any([waited.future, cancelled]);
        timer.cancel();
        if (stop) return null;
        final session = await client.pollDeviceLogin(login.deviceCode);
        if (session != null) return session;
      }
      return null;
    });
    if (session != null) {
      await _complete(server, session);
      return true;
    }
    if (stop) return false;
    throw const DenException('expired', 'Sign-in timed out.');
  }

  Future<void> _complete(Uri server, DenSession session) async {
    final (info, models) = await _once(
      server,
      session.token,
      (client) async => (
        await client.info(),
        await client.models().catchError((_) => <String>[]),
      ),
    );
    // Signing in again replaces the old session and its token.
    if (connected) await signOut();
    await app.services.writeSecret(DenAccount.tokenKey, session.token);
    final signedIn = DenAccount(
      server: server,
      serverName: info.name,
      user: session.user,
      deviceId: session.deviceId,
    );
    await app.settings.setString(
      DenAccount.settingsKey,
      jsonEncode(signedIn.toJson()),
    );
    await _saveProvider(signedIn, session.token, models);
    // Everything already on this device joins the account.
    await store.enable();
    cloudPreferred = await app.settings.getString(cloudKey) != 'off';
    account = signedIn;
    this.info = info;
    _start(session.token);
    _emit();
  }

  Future<void> _saveProvider(
    DenAccount account,
    String token,
    List<String> models,
  ) async {
    final existing = app.providers
        .where((p) => p.id == DenAccount.providerId)
        .firstOrNull;
    final model = existing != null && models.contains(existing.model)
        ? existing.model
        : (models.firstOrNull ?? existing?.model ?? '');
    final config = ProviderConfig(
      id: DenAccount.providerId,
      displayName: account.serverName,
      apiType: ApiType.chatCompletions,
      // Keeps a sub-path, for a Den behind a reverse proxy at /den.
      baseUrl: account.server
          .replace(path: '${account.server.path}/v1')
          .toString(),
      model: model,
      // The gateway forwards to hosted models; never call it on-device.
      isLocal: false,
    );
    final first = app.providers.isEmpty;
    await app.saveProvider(config, key: token);
    if (first && model.isNotEmpty) {
      await app.selectProvider(DenAccount.providerId, model: model);
    }
  }

  void _start(String token) {
    final current = account!;
    final engine = _engine = SyncEngine(
      client: _clientFactory(current.server, token),
      ledger: store,
      deviceId: current.deviceId,
      onApplied: (result) => unawaited(app.reloadAfterSync(result)),
      onStatus: (next) {
        status = next;
        _emit();
      },
      onModelsChanged: () => unawaited(
        app.refreshProviderModels(providerId: DenAccount.providerId),
      ),
      onAccountChanged: () => unawaited(_refreshAccount()),
      onSignedOut: () => unawaited(_tokenRevoked()),
      onRun: _onRun,
      onConnectorsChanged: () => unawaited(_refreshConnectors()),
      onConnected: () => unawaited(_refreshServer()),
    );
    _tableUpdates ??= app.database
        .tableUpdates(
          TableUpdateQuery.onAllTables([
            app.database.conversationRecords,
            app.database.messageRecords,
            app.database.memories,
            app.database.settingRecords,
          ]),
        )
        .listen((_) => unawaited(_localChange()));
    _lifecycle ??= AppLifecycleListener(
      onResume: () {
        _recoverReceipts();
        _engine?.startLive();
        _engine?.schedule(Duration.zero);
      },
      onHide: () => _engine?.stopLive(),
    );
    app.addListener(_watchGeneration);
    engine.startLive();
    unawaited(engine.sync());
    // Also when the event stream cannot connect, as behind some proxies.
    unawaited(_refreshServer());
  }

  /// Uploads soon after local edits, but not on every save of a reply that
  /// is still streaming: that waits until the reply ends.
  Future<void> _localChange() async {
    final engine = _engine;
    if (engine == null || app.isGenerating) return;
    if (await store.pendingCount() > 0) engine.schedule();
  }

  void _watchGeneration() {
    final generating = app.isGenerating;
    if (_wasGenerating && !generating) _engine?.schedule();
    _wasGenerating = generating;
    _follow();
  }

  Future<void> syncNow() async => _engine?.sync();

  Future<void> setCloudPreferred(bool value) async {
    cloudPreferred = value;
    _emit();
    await app.settings.setString(cloudKey, value ? null : 'off');
  }

  void _recoverReceipts() {
    if (codeaw case final DenClient client) {
      unawaited(CodeawReceipts.recover(client));
    }
  }

  /// Reads what may have changed while the event stream was down: the
  /// server's features, this account, its runs and connectors.
  Future<void> _refreshServer() async {
    final engine = _engine;
    if (engine == null) return;
    try {
      final fetched = await engine.client.info();
      if (!identical(engine, _engine)) return;
      info = fetched;
    } on Object {
      return;
    }
    _recoverReceipts();
    unawaited(_refreshAccount());
    if (info!.features.contains('connectors')) unawaited(_refreshConnectors());
    if (info!.features.contains('runs')) {
      try {
        final active = await engine.client.runs(active: true);
        if (!identical(engine, _engine)) return;
        runs
          ..clear()
          ..addAll({for (final run in active) run.conversationId: run});
      } on Object {
        // Shown again on the next connection.
      }
    }
    _follow();
    _emit();
  }

  Future<void> _refreshConnectors() async {
    final engine = _engine;
    if (engine == null) return;
    try {
      final list = await engine.client.connectors();
      if (!identical(engine, _engine)) return;
      connectors = list;
      _emit();
    } on Object {
      // Kept until the next refresh.
    }
  }

  void _onRun(DenRun run) {
    final previous = runs[run.conversationId];
    if (run.active) {
      runs[run.conversationId] = run;
    } else if (previous?.id == run.id) {
      runs.remove(run.conversationId);
      if (!_finished.isClosed) _finished.add(run);
    }
    _follow();
    _emit();
  }

  /// Has the server answer [parentId] of [conversation], after pushing it:
  /// the server answers only what it has.
  Future<DenRun> startRun(
    Conversation conversation,
    String parentId, {
    String? model,
    bool generateTitle = false,
    bool? tools,
  }) async {
    final engine = _engine;
    if (engine == null || !answersOnServer) {
      throw const DenException('unavailable', 'Cloud replies are off.');
    }
    await engine.sync();
    if (!identical(engine, _engine)) {
      throw const DenException('unavailable', 'Signed out.');
    }
    final run = await engine.client.startRun(
      conversationId: conversation.id,
      parentId: parentId,
      model: model,
      generateTitle: generateTitle,
      tools: tools,
    );
    // An event about this run may have arrived first.
    if (runs[run.conversationId]?.id != run.id) {
      runs[run.conversationId] = run;
    }
    _follow();
    _emit();
    return run;
  }

  Future<void> stopRun(String conversationId) async {
    final run = runs[conversationId];
    final engine = _engine;
    if (run == null || engine == null) return;
    _onRun(await engine.client.stopRun(run.id));
  }

  /// The latest runs of this account, newest first.
  Future<List<DenRun>> recentRuns() async {
    final engine = _engine;
    if (engine == null || !cloudAvailable) return const [];
    return engine.client.runs(limit: 30);
  }

  /// Follows the run of the open conversation, so its reply shows as it is
  /// written. A finished run stays shown until its messages have synced.
  void _follow() {
    if (_disposed) return;
    final id = app.conversation?.id;
    final run = runs[id];
    final live = _live;
    if (live != null) {
      final same =
          live.conversationId == id &&
          (run == null || run.id == live.run.id) &&
          !(live.ended && _settled(live));
      if (same) return;
      _dropLive();
    }
    final engine = _engine;
    if (run == null || !run.active || engine == null) return;
    _live = DenRunLive(engine.client, run)..addListener(_showLive);
    _showLive();
  }

  /// Every message of [live] is stored on this device.
  bool _settled(DenRunLive live) => live.reply.pending.every(
    (message) => app.tree.messageById(message.id) != null,
  );

  void _showLive() {
    final live = _live;
    if (live == null || _disposed) return;
    if (!app.isGenerating) app.liveResponse.value = live.partial;
    // Handled before the reply is shown: showing it may drop [live] at once,
    // when everything it wrote is already stored.
    final ended = live.ended && _settleTimer == null;
    final run = live.run;
    if (ended) {
      if (runs[run.conversationId]?.id == run.id) {
        runs.remove(run.conversationId);
      }
      // Its last messages arrive by sync; stop waiting for them eventually.
      _settleTimer = Timer(const Duration(seconds: 20), () {
        if (identical(_live, live)) _dropLive();
        _emit();
      });
      _engine?.schedule(Duration.zero);
    }
    if (identical(_live, live) && live.revision != _shownRevision) {
      _shownRevision = live.revision;
      app.showRemoteReply(live.reply);
    }
    if (!ended) return;
    if (run.status == 'error' && run.leafId == null) {
      app.showRemoteFailure(run.conversationId);
    }
    _emit();
  }

  void _dropLive() {
    final live = _live;
    _live = null;
    _shownRevision = -1;
    _settleTimer?.cancel();
    _settleTimer = null;
    if (live == null) return;
    live.removeListener(_showLive);
    // It may be notifying right now; dispose of it afterwards.
    scheduleMicrotask(live.dispose);
    if (app.remoteReply?.runId == live.run.id) app.showRemoteReply(null);
    if (!app.isGenerating) app.liveResponse.value = null;
  }

  Future<void> _refreshAccount() async {
    final current = account;
    final engine = _engine;
    if (current == null || engine == null) return;
    try {
      final me = await engine.client.me();
      account = current.copyWith(user: me.user);
      await app.settings.setString(
        DenAccount.settingsKey,
        jsonEncode(account!.toJson()),
      );
      _emit();
    } on Object {
      // Shown again on the next successful refresh.
    }
  }

  /// The token was revoked elsewhere (or the account disabled): stop syncing
  /// but keep the local data, as after signing out.
  Future<void> _tokenRevoked() async {
    if (!connected) return;
    await signOut(revoke: false);
  }

  /// Stops syncing and removes the Den provider. Chats and memories already
  /// on the device stay.
  Future<void> signOut({bool revoke = true}) async {
    final engine = _engine;
    _engine = null;
    engine?.dispose();
    app.removeListener(_watchGeneration);
    _dropLive();
    runs.clear();
    connectors = const [];
    info = null;
    if (revoke) {
      try {
        await engine?.client.logout();
      } on Object {
        // Offline: the token can still be revoked from the Den's web page.
      }
    }
    engine?.client.close();
    await store.disable();
    await app.services.writeSecret(DenAccount.tokenKey, null);
    await app.settings.setString(DenAccount.settingsKey, null);
    if (app.providers.any((p) => p.id == DenAccount.providerId)) {
      await app.deleteProvider(DenAccount.providerId);
    }
    account = null;
    status = const SyncStatus();
    _emit();
  }

  @override
  void dispose() {
    _disposed = true;
    _settleTimer?.cancel();
    _live
      ?..removeListener(_showLive)
      ..dispose();
    _live = null;
    unawaited(_finished.close());
    _engine?.dispose();
    _engine?.client.close();
    unawaited(_tableUpdates?.cancel());
    _lifecycle?.dispose();
    app.removeListener(_watchGeneration);
    super.dispose();
  }
}
