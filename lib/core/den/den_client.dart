import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as cipher;
import 'package:http/http.dart' as http;

import '../util/json.dart';
import 'codeaw.dart';

part 'codeaw_artifacts.dart';
part 'codeaw_delegations.dart';
part 'codeaw_requests.dart';
part 'codeaw_memory.dart';

/// A Den answered with an error, or could not be reached ([code]
/// `unreachable`). Branch on [code]; [message] is for people.
final class DenException implements Exception {
  const DenException(this.code, this.message, {this.status});
  final String code;
  final String message;
  final int? status;

  @override
  String toString() => message;
}

final class DenInfo {
  const DenInfo({
    required this.name,
    required this.version,
    required this.setupRequired,
    required this.registration,
    required this.passwordLogin,
    required this.oauth,
    this.features = const {},
  });

  factory DenInfo.fromJson(JsonMap json) => DenInfo(
    name: asString(json['name']) ?? 'Tako Den',
    version: asString(json['version']) ?? '',
    setupRequired: asBool(json['setupRequired']) ?? false,
    registration: asString(json['registration']) ?? 'closed',
    passwordLogin: asBool(json['passwordLogin']) ?? true,
    oauth: [
      for (final item in asList(json['oauth']) ?? const [])
        if (asMap(item) case final m?)
          if (asString(m['id']) case final id?)
            (id: id, name: asString(m['name']) ?? id),
    ],
    features: {
      for (final item in asList(json['features']) ?? const []) ?asString(item),
    },
  );

  final String name;
  final String version;
  final bool setupRequired;

  /// `closed`, `invite` or `open`.
  final String registration;
  final bool passwordLogin;
  final List<({String id, String name})> oauth;

  /// What the server offers, such as `runs` (it can answer chats itself).
  final Set<String> features;
}

final class DenUser {
  const DenUser({
    required this.id,
    required this.username,
    required this.displayName,
    required this.isAdmin,
    this.permissions = const {},
  });

  factory DenUser.fromJson(JsonMap json) => DenUser(
    id: asString(json['id']) ?? '',
    username: asString(json['username']) ?? '',
    displayName: asString(json['displayName']) ?? '',
    isAdmin: json['role'] == 'admin' || json['isAdmin'] == true,
    permissions: asMap(json['permissions']) ?? const {},
  );

  final String id;
  final String username;
  final String displayName;
  final bool isAdmin;

  /// Effective permissions; servers before cloud runs leave them out.
  final JsonMap permissions;

  /// May have the server answer chats. Absent means an older server.
  bool get mayRunInCloud => permissions['cloudRuns'] != false;

  String get label => displayName.isEmpty ? username : displayName;

  JsonMap toJson() => {
    'id': id,
    'username': username,
    'displayName': displayName,
    'role': isAdmin ? 'admin' : 'user',
    if (permissions.isNotEmpty) 'permissions': permissions,
  };
}

final class DenSession {
  const DenSession({
    required this.token,
    required this.deviceId,
    required this.user,
  });

  factory DenSession.fromJson(JsonMap json) => DenSession(
    token: asString(json['token']) ?? '',
    deviceId: asString(asMap(json['device'])?['id']) ?? '',
    user: DenUser.fromJson(asMap(json['user']) ?? const {}),
  );

  final String token;
  final String deviceId;
  final DenUser user;
}

/// The first step of signing in through a browser.
final class DenDeviceLogin {
  const DenDeviceLogin({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.expiresIn,
    required this.interval,
  });

  final String deviceCode;
  final String userCode;
  final Uri verificationUrl;
  final Duration expiresIn;
  final Duration interval;

  /// The OAuth sign-in that continues to [verificationUrl]. Built on that
  /// URL's origin, the Den's public address, since the provider returns
  /// there and the browser keeps the sign-in's state cookie for it; the
  /// address typed into the app may be a different one, such as a LAN IP.
  Uri oauthStart(String providerId) {
    final segments = verificationUrl.pathSegments;
    final base = segments.isNotEmpty && segments.last == 'link'
        ? segments.sublist(0, segments.length - 1)
        : segments;
    return verificationUrl.replace(
      pathSegments: [...base, 'v1', 'auth', 'oauth', providerId, 'start'],
      queryParameters: {'device': userCode},
    );
  }
}

/// A synced record as the server stores it.
final class DenRecord {
  const DenRecord({
    required this.collection,
    required this.id,
    required this.version,
    required this.seq,
    required this.deleted,
    this.data,
    this.deviceId,
  });

  factory DenRecord.fromJson(JsonMap json) => DenRecord(
    collection: asString(json['collection']) ?? '',
    id: asString(json['id']) ?? '',
    version: asInt(json['version']) ?? 0,
    seq: asInt(json['seq']) ?? 0,
    deleted: asBool(json['deleted']) ?? false,
    data: asMap(json['data']),
    deviceId: asString(json['deviceId']),
  );

  final String collection;
  final String id;
  final int version;
  final int seq;
  final bool deleted;
  final JsonMap? data;
  final String? deviceId;
}

/// A local change on its way to the server.
final class DenChange {
  const DenChange({
    required this.collection,
    required this.id,
    required this.baseVersion,
    this.data,
  });

  final String collection;
  final String id;
  final int baseVersion;

  /// Null for a deletion.
  final JsonMap? data;

  JsonMap toJson() => {
    'collection': collection,
    'id': id,
    'baseVersion': baseVersion,
    if (data == null) 'deleted': true else 'data': data,
  };
}

sealed class DenPushResult {
  const DenPushResult(this.collection, this.id);
  final String collection;
  final String id;
}

final class DenPushed extends DenPushResult {
  const DenPushed(super.collection, super.id, this.version);
  final int version;
}

/// The server's copy changed since the base version; [current] is null when
/// the server has no such record.
final class DenPushConflict extends DenPushResult {
  const DenPushConflict(super.collection, super.id, this.current);
  final DenRecord? current;
}

final class DenPushRejected extends DenPushResult {
  const DenPushRejected(super.collection, super.id, this.reason);
  final String reason;
}

final class DenPullPage {
  const DenPullPage(
    this.records,
    this.seq, {
    this.more = false,
    this.reset = false,
  });
  final List<DenRecord> records;
  final int seq;
  final bool more;
  final bool reset;
}

/// One server-sent event from `GET /v1/events`.
final class DenEvent {
  const DenEvent(this.name, this.data);
  final String name;
  final JsonMap data;
}

/// The server answering a message of a synced conversation (a cloud run).
final class DenRun {
  const DenRun({
    required this.id,
    required this.conversationId,
    required this.parentId,
    required this.model,
    required this.status,
    this.title = '',
    this.errorCode,
    this.errorMessage,
    this.activity,
    this.activeTool,
    this.leafId,
    this.steps = 0,
    this.toolCalls = 0,
    this.createdAt,
    this.finishedAt,
  });

  factory DenRun.fromJson(JsonMap json) {
    final error = asMap(json['error']);
    return DenRun(
      id: asString(json['id']) ?? '',
      conversationId: asString(json['conversationId']) ?? '',
      parentId: asString(json['parentId']) ?? '',
      model: asString(json['model']) ?? '',
      status: asString(json['status']) ?? 'error',
      title: asString(json['title']) ?? '',
      errorCode: asString(error?['code']),
      errorMessage: asString(error?['message']),
      activity: asString(json['activity']),
      activeTool: asString(json['activeTool']),
      leafId: asString(json['leafId']),
      steps: asInt(json['steps']) ?? 0,
      toolCalls: asInt(json['toolCalls']) ?? 0,
      createdAt: DateTime.tryParse(asString(json['createdAt']) ?? ''),
      finishedAt: DateTime.tryParse(asString(json['finishedAt']) ?? ''),
    );
  }

  final String id;
  final String conversationId;
  final String parentId;
  final String model;

  /// `queued`, `running`, `done`, `error` or `stopped`.
  final String status;
  final String title;
  final String? errorCode;
  final String? errorMessage;

  /// `thinking`, `writing` or `tool` while running.
  final String? activity;
  final String? activeTool;
  final String? leafId;
  final int steps;
  final int toolCalls;
  final DateTime? createdAt;
  final DateTime? finishedAt;

  bool get active => status == 'queued' || status == 'running';
}

/// A remote MCP server the Den reaches for its runs.
final class DenConnector {
  const DenConnector({
    required this.id,
    required this.name,
    required this.displayName,
    required this.auth,
    required this.enabled,
    required this.ready,
    required this.shared,
    this.connected,
    this.toolCount,
    this.error,
  });

  factory DenConnector.fromJson(JsonMap json) {
    final status = asMap(json['status']);
    return DenConnector(
      id: asString(json['id']) ?? '',
      name: asString(json['name']) ?? '',
      displayName: asString(json['displayName']) ?? '',
      auth: asString(json['auth']) ?? 'none',
      enabled: asBool(json['enabled']) ?? false,
      ready: asBool(json['ready']) ?? false,
      shared: json['source'] == 'admin',
      connected: asBool(asMap(json['oauth'])?['connected']),
      toolCount: asInt(status?['toolCount']),
      error: status?['ok'] == false ? asString(status?['error']) : null,
    );
  }

  final String id;
  final String name;
  final String displayName;

  /// `none`, `bearer`, `headers` or `oauth`.
  final String auth;
  final bool enabled;
  final bool ready;
  final bool shared;

  /// OAuth connectors: whether this account connected.
  final bool? connected;
  final int? toolCount;
  final String? error;
}

/// Turns what a person types into a server address: adds a scheme (HTTP only
/// for addresses that stay inside a home network) and drops a pasted `/v1`.
Uri? normalizeDenUrl(String input) {
  var text = input.trim();
  if (text.isEmpty) return null;
  if (!text.contains('://')) {
    final host = text.split(RegExp('[:/]')).first;
    text = '${_isLocalHost(host) ? 'http' : 'https'}://$text';
  }
  final uri = Uri.tryParse(text);
  if (uri == null ||
      !(uri.scheme == 'http' || uri.scheme == 'https') ||
      uri.host.isEmpty) {
    return null;
  }
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path.endsWith('/v1')) path = path.substring(0, path.length - 3);
  // Not Uri.replace: a null query or fragment there keeps the old one.
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: path,
  );
}

bool _isLocalHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h.endsWith('.local') || !h.contains('.')) {
    return true;
  }
  final parts = h.split('.').map(int.tryParse).toList();
  if (parts.length != 4 || parts.any((p) => p == null)) return false;
  final [a!, b!, ...] = parts;
  return a == 10 ||
      a == 127 ||
      (a == 192 && b == 168) ||
      (a == 172 && b >= 16 && b <= 31) ||
      // Tailscale and other carrier-grade NAT addresses.
      (a == 100 && b >= 64 && b <= 127);
}

final class DenClient implements CodeawApi {
  DenClient(this.server, {this.token, http.Client? client})
    : _client = client ?? http.Client();

  final Uri server;
  final String? token;
  final http.Client _client;

  static const _timeout = Duration(seconds: 30);

  DenClient withToken(String token) =>
      DenClient(server, token: token, client: _client);

  Uri url(String path, [Map<String, String>? query]) => server.replace(
    path: '${server.path}/$path',
    queryParameters: query == null || query.isEmpty ? null : query,
  );

  Future<DenInfo> info() async {
    final json = await _send('GET', 'v1/info');
    if (json['name'] == null || json['version'] == null) {
      throw const DenException('not_den', 'This address is not a Tako Den.');
    }
    return DenInfo.fromJson(json);
  }

  Future<DenSession> login(
    String username,
    String password,
    String deviceName,
  ) async => DenSession.fromJson(
    await _send('POST', 'v1/auth/login', {
      'username': username,
      'password': password,
      'deviceName': deviceName,
    }),
  );

  Future<DenSession> register(
    String username,
    String password,
    String deviceName, {
    String? inviteCode,
  }) async => DenSession.fromJson(
    await _send('POST', 'v1/auth/register', {
      'username': username,
      'password': password,
      'deviceName': deviceName,
      if (inviteCode != null && inviteCode.isNotEmpty) 'inviteCode': inviteCode,
    }),
  );

  Future<DenSession> claimPairCode(String code, String deviceName) async =>
      DenSession.fromJson(
        await _send('POST', 'v1/pair/claim', {
          'code': code,
          'deviceName': deviceName,
        }),
      );

  Future<DenDeviceLogin> startDeviceLogin(
    String deviceName, {
    String? platform,
  }) async {
    final json = await _send('POST', 'v1/auth/device', {
      'deviceName': deviceName,
      'platform': ?platform,
    });
    return DenDeviceLogin(
      deviceCode: asString(json['deviceCode']) ?? '',
      userCode: asString(json['userCode']) ?? '',
      verificationUrl:
          Uri.tryParse(asString(json['verificationUrl']) ?? '') ?? url('link'),
      expiresIn: Duration(seconds: asInt(json['expiresIn']) ?? 600),
      interval: Duration(seconds: (asInt(json['interval']) ?? 3).clamp(1, 30)),
    );
  }

  /// Null while the user has not decided yet.
  Future<DenSession?> pollDeviceLogin(String deviceCode) async {
    final response = await _raw('POST', 'v1/auth/device/poll', {
      'deviceCode': deviceCode,
    });
    if (response.statusCode == 202) return null;
    return DenSession.fromJson(_decode(response));
  }

  /// The page that starts OAuth with [providerId] and then confirms the
  /// device sign-in [userCode].
  Future<({DenUser user, int seq})> me() async {
    final json = await _send('GET', 'v1/me');
    return (
      user: DenUser.fromJson(asMap(json['user']) ?? const {}),
      seq: asInt(json['seq']) ?? 0,
    );
  }

  Future<void> logout() => _send('POST', 'v1/auth/logout');

  Future<List<String>> models() async {
    final json = await _send('GET', 'v1/models');
    return [
      for (final item in asList(json['data']) ?? const [])
        ?asString(asMap(item)?['id']),
    ];
  }

  Future<List<DenPushResult>> push(List<DenChange> changes) async {
    final json = await _send('POST', 'v1/sync/push', {
      'changes': [for (final c in changes) c.toJson()],
    });
    return [
      for (final item in asList(json['results']) ?? const [])
        if (asMap(item) case final r?) _pushResult(r),
    ];
  }

  DenPushResult _pushResult(JsonMap r) {
    final collection = asString(r['collection']) ?? '';
    final id = asString(r['id']) ?? '';
    return switch (r['status']) {
      'ok' => DenPushed(collection, id, asInt(r['version']) ?? 0),
      'conflict' => DenPushConflict(
        collection,
        id,
        asMap(r['current']) == null
            ? null
            : DenRecord.fromJson(asMap(r['current'])!),
      ),
      _ => DenPushRejected(collection, id, asString(r['reason']) ?? 'rejected'),
    };
  }

  Future<DenPullPage> pull(int since, {int limit = 500}) async {
    final json = await _send('GET', 'v1/sync/pull', null, {
      'since': '$since',
      'limit': '$limit',
    });
    return DenPullPage(
      [
        for (final item in asList(json['changes']) ?? const [])
          if (asMap(item) case final r?) DenRecord.fromJson(r),
      ],
      asInt(json['seq']) ?? since,
      more: asBool(json['more']) ?? false,
      reset: asBool(json['reset']) ?? false,
    );
  }

  /// Asks the server to answer [parentId] of [conversationId]; both must
  /// already be pushed.
  Future<DenRun> startRun({
    required String conversationId,
    required String parentId,
    String? model,
    bool generateTitle = false,

    /// False to answer without tools; the server's choice when null.
    bool? tools,
  }) async => DenRun.fromJson(
    await _send('POST', 'v1/runs', {
      'conversationId': conversationId,
      'parentId': parentId,
      'model': ?model,
      if (generateTitle) 'generateTitle': true,
      'tools': ?tools,
    }),
  );

  Future<DenRun> stopRun(String id) async =>
      DenRun.fromJson(await _send('POST', 'v1/runs/$id/stop', const {}));

  Future<List<DenRun>> runs({bool active = false, int limit = 50}) async {
    final json = await _send('GET', 'v1/runs', null, {
      if (active) 'active': '1',
      'limit': '$limit',
    });
    return [
      for (final item in asList(json['runs']) ?? const [])
        if (asMap(item) case final r?) DenRun.fromJson(r),
    ];
  }

  /// A run's progress: `snapshot`, `delta`, `tool_call`, `tool_result`,
  /// `message`, `run` and `end`.
  Stream<DenEvent> runEvents(String id, {Future<void>? cancel}) =>
      _stream('v1/runs/$id/events', cancel: cancel);

  Future<JsonMap> codeawTaskList(String deviceId) =>
      _send('GET', 'v1/codeaw/devices/${codeawDeviceId(deviceId)}/commands');

  Future<JsonMap> codeawSubmit(String deviceId, JsonMap envelope) => _send(
    'POST',
    'v1/codeaw/devices/${codeawDeviceId(deviceId)}/commands',
    envelope,
  );

  Future<JsonMap> codeawWithdraw(
    String deviceId,
    String grant,
    String key,
  ) => _send(
    'POST',
    'v1/codeaw/devices/${codeawDeviceId(deviceId)}/commands/${CodeawRef(deviceId, key).id}/withdraw',
    {'v': 1, 'grantId': grant},
  );

  Future<JsonMap> codeawServices(String deviceId) async {
    final data = await _send(
      'GET',
      'v1/codeaw/devices/${codeawDeviceId(deviceId)}/services',
    );
    checkCodeawVersion(data);
    return data;
  }

  Future<CodeawPair> codeawServiceCode(String deviceId, String scope) async {
    final data = await _send(
      'POST',
      'v1/codeaw/devices/${codeawDeviceId(deviceId)}/services',
      {'v': 1, 'scope': scope},
    );
    checkCodeawVersion(data);
    final code = data['code'];
    if (code is! String ||
        !RegExp(
          r'^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$',
        ).hasMatch(code)) {
      throw const FormatException('Invalid service code');
    }
    return CodeawPair(
      code,
      DateTime.fromMillisecondsSinceEpoch(
        data['expiresAt'] as int,
        isUtc: true,
      ),
    );
  }

  Future<void> revokeCodeawService(String deviceId, String grantId) async {
    final data = await _send(
      'DELETE',
      'v1/codeaw/devices/${codeawDeviceId(deviceId)}/services/${codeawDeviceId(grantId)}',
    );
    checkCodeawVersion(data);
    if (data['ok'] != true) throw const FormatException('Not revoked');
  }

  @override
  Future<List<CodeawDevice>> codeawDevices() async {
    final data = await _send('GET', 'v1/codeaw/devices');
    checkCodeawVersion(data);
    final devices = asList(data['devices']);
    if (devices == null || devices.length > 12) {
      throw const FormatException('Invalid device list');
    }
    final result = [
      for (final entry in devices)
        CodeawDevice.fromJson(asMap(entry) ?? const {}),
    ];
    if (result.map((d) => d.id).toSet().length != result.length) {
      throw const FormatException('Duplicate device');
    }
    return result;
  }

  @override
  Future<CodeawPair> pairCodeaw(String name, {required bool shareRuns}) async =>
      CodeawPair.fromJson(
        await _send('POST', 'v1/codeaw/codes', {
          'v': 1,
          'name': name,
          'shareRuns': shareRuns,
        }),
        shareRuns: shareRuns,
      );

  @override
  Future<void> revokeCodeaw(String deviceId) async {
    final data = await _send(
      'DELETE',
      'v1/codeaw/devices/${codeawDeviceId(deviceId)}',
    );
    checkCodeawVersion(data);
    if (data['ok'] != true) {
      throw const FormatException('Revocation not confirmed');
    }
  }

  @override
  Future<CodeawRun> codeawDetail(CodeawRef ref) async {
    final data = await _send(
      'GET',
      'v1/codeaw/devices/${ref.deviceId}/runs/${ref.id}',
    );
    checkCodeawVersion(data);
    final run = CodeawRun.fromJson(
      codeawDeviceId(data['deviceId']),
      asMap(data['run']) ?? const {},
      detailed: true,
    );
    if (run.ref != ref) {
      throw const FormatException('Mismatched Codeaw resource');
    }
    return run;
  }

  @override
  Stream<void> codeawNotices(Future<void> cancel) =>
      _stream('v1/codeaw/events', cancel: cancel)
          .where((event) => event.name == 'open' || event.name == 'codeaw')
          .map((_) {});

  Future<List<DenConnector>> connectors() async {
    final json = await _send('GET', 'v1/connectors');
    return [
      for (final item in asList(json['connectors']) ?? const [])
        if (asMap(item) case final c?) DenConnector.fromJson(c),
    ];
  }

  /// Server-sent events until the connection ends or [cancel] completes.
  Stream<DenEvent> events({Future<void>? cancel}) =>
      _stream('v1/events', cancel: cancel);

  Stream<DenEvent> _stream(String path, {Future<void>? cancel}) async* {
    final request = http.Request('GET', url(path))
      ..headers.addAll(_headers(json: false))
      ..followRedirects = false;
    final response = await _client.send(request).timeout(_timeout);
    if (response.statusCode != 200) {
      throw _error(response.statusCode, await response.stream.bytesToString());
    }
    // Tells listeners the stream is open before any event arrives.
    yield const DenEvent('open', {});
    final lines = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final controller = StreamController<String>();
    final subscription = lines.listen(
      (line) {
        if (!controller.isClosed) controller.add(line);
      },
      onError: (Object error, StackTrace stack) {
        if (!controller.isClosed) controller.addError(error, stack);
      },
      onDone: () {
        if (!controller.isClosed) unawaited(controller.close());
      },
    );
    unawaited(
      cancel?.then((_) {
        // Ends the loop below at once: cancelling a connection that sends
        // nothing may not finish until it does.
        if (!controller.isClosed) unawaited(controller.close());
        unawaited(subscription.cancel());
      }),
    );
    var name = 'message';
    final data = StringBuffer();
    await for (final line in controller.stream) {
      if (line.isEmpty) {
        if (data.isNotEmpty) {
          yield DenEvent(name, tryDecodeObject(data.toString()) ?? const {});
        }
        name = 'message';
        data.clear();
      } else if (line.startsWith('event:')) {
        name = line.substring(6).trim();
      } else if (line.startsWith('data:')) {
        data.write(line.substring(5).trim());
      }
    }
  }

  void close() => _client.close();

  Map<String, String> _headers({bool json = true}) => {
    if (json) 'content-type': 'application/json',
    if (token != null) 'authorization': 'Bearer $token',
  };

  Future<http.Response> _raw(
    String method,
    String path, [
    JsonMap? body,
    Map<String, String>? query,
  ]) async {
    final request = http.Request(method, url(path, query))
      ..headers.addAll(_headers())
      ..followRedirects = false;
    if (body != null) request.body = jsonEncode(body);
    try {
      return await http.Response.fromStream(
        await _client.send(request).timeout(_timeout),
      );
    } on DenException {
      rethrow;
    } on Object catch (e) {
      throw DenException('unreachable', '$e');
    }
  }

  Future<JsonMap> _send(
    String method,
    String path, [
    JsonMap? body,
    Map<String, String>? query,
  ]) async => _decode(await _raw(method, path, body, query));

  JsonMap _decode(http.Response response) {
    final text = utf8.decode(response.bodyBytes, allowMalformed: true);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return tryDecodeObject(text) ?? const {};
    }
    throw _error(response.statusCode, text);
  }

  DenException _error(int status, String body) {
    final error = asMap(tryDecodeObject(body)?['error']);
    return DenException(
      asString(error?['code']) ?? 'http_$status',
      asString(error?['message']) ?? 'HTTP $status',
      status: status,
    );
  }
}
