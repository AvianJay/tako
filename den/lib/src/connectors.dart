import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

import 'api.dart';
import 'events.dart';
import 'grants.dart';
import 'mcp.dart';
import 'mcp_oauth.dart';
import 'network_guard.dart';
import 'run_tools.dart';
import 'secrets.dart';
import 'settings.dart';
import 'store.dart';

const connectorAuthKinds = ['none', 'bearer', 'headers', 'oauth'];

const _forbiddenHeaders = {
  'host',
  'content-length',
  'content-type',
  'accept',
  'connection',
  'transfer-encoding',
  'cookie',
};

/// Tool lists are asked for again after this long.
const _toolsLifetime = Duration(minutes: 5);

/// Idle MCP clients (and their sessions) are closed after this long.
const _clientIdle = Duration(minutes: 5);

/// A remote MCP server. [secret] is the encrypted JSON of its token, header
/// values and OAuth client credentials.
final class Connector {
  Connector(this.data, this.secret, {this.ownerId});
  final Map<String, Object?> data;
  final String secret;
  final String? ownerId;

  String get id => data['id'] as String;
  String get name => data['name'] as String;
  String get displayName => data['displayName'] as String;
  String get url => data['url'] as String;
  String get auth => data['auth'] as String;
  bool get enabled => data['enabled'] == true;
  bool get own => ownerId != null;
  String get updatedAt => data['updatedAt'] as String;
  List<String> get disabledTools =>
      ((data['disabledTools'] as List?) ?? const []).cast<String>();
  Map get access =>
      (data['access'] as Map?) ?? const {'allUsers': true, 'userIds': []};
}

/// A tool of a connector as clients see it.
typedef ConnectorTool = ({McpTool tool, String modelName, bool enabled});

/// Connectors (remote MCP servers): storage, access, the MCP clients that
/// reach them, OAuth for those that need it, and their tools for runs.
final class Connectors {
  Connectors(
    this.store,
    this.settings,
    this.secrets,
    this.grants,
    this.events, {
    required HostResolver? resolver,
    http.Client? client,
  }) : _client = client ?? http.Client(),
       _guardedClient =
           client ?? NetworkGuard(resolver: resolver).client(() => false),
       _ownsClients = client == null {
    _sweeper = Timer.periodic(const Duration(minutes: 1), (_) => _sweep());
  }

  final Store store;
  final Settings settings;
  final Secrets secrets;
  final Grants grants;
  final EventHub events;
  final http.Client _client;
  final http.Client _guardedClient;
  final bool _ownsClients;
  late final Timer _sweeper;

  final _clients = <String, ({McpClient client, DateTime used})>{};
  final _toolCache = <String, (DateTime, List<McpTool>, McpServerInfo)>{};
  final _refreshing = <String, Future<McpTokens?>>{};

  // --- Storage -------------------------------------------------------------

  List<Connector> list({String? ownerId}) => [
    for (final row in store.db.select(
      'SELECT * FROM connectors WHERE owner_id IS ? ORDER BY created_at, id',
      [ownerId],
    ))
      Connector(
        jsonDecode(row['data'] as String) as Map<String, Object?>,
        row['secret'] as String,
        ownerId: ownerId,
      ),
  ];

  Connector get(String id, {String? ownerId}) =>
      list(ownerId: ownerId).where((c) => c.id == id).firstOrNull ??
      (throw const ApiException(404, 'not_found'));

  /// Shared connectors the user may use, then their own.
  List<Connector> visible(User user) => [
    for (final connector in list())
      if (user.isAdmin ||
          connector.access['allUsers'] == true ||
          (connector.access['userIds'] as List? ?? const []).contains(user.id))
        connector,
    if (user.permissions['ownConnectors'] == true) ...list(ownerId: user.id),
  ];

  Connector visibleConnector(User user, String id) =>
      visible(user).where((c) => c.id == id).firstOrNull ??
      (throw const ApiException(404, 'not_found'));

  Future<Map<String, Object?>> _secrets(Connector connector) async {
    if (connector.secret.isEmpty) return {};
    final text = await secrets.decrypt(
      connector.secret,
      'connector:${connector.id}',
    );
    return text.isEmpty ? {} : jsonDecode(text) as Map<String, Object?>;
  }

  Future<String> _sealSecrets(String id, Map<String, Object?> values) {
    final kept = {
      for (final entry in values.entries)
        if (entry.value != null &&
            !(entry.value is String && (entry.value as String).isEmpty) &&
            !(entry.value is Map && (entry.value as Map).isEmpty))
          entry.key: entry.value,
    };
    return kept.isEmpty
        ? Future.value('')
        : secrets.encrypt(jsonEncode(kept), 'connector:$id');
  }

  Future<Connector> save(
    Map<String, Object?> changes, {
    String? ownerId,
    String? id,
  }) async {
    final old = id == null ? null : get(id, ownerId: ownerId);
    final data = {...?old?.data, ...changes};
    final name = string(data, 'name');
    if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,31}$').hasMatch(name)) {
      fail(400, 'invalid_name');
    }
    if (list(ownerId: ownerId).any((c) => c.name == name && c.id != id)) {
      fail(409, 'name_taken');
    }
    final uri = httpUrl(string(data, 'url', max: 2048));
    if (ownerId != null && !settings.allowPrivate) {
      NetworkGuard().literal(uri);
    }
    final auth = string(data, 'auth', fallback: 'none');
    if (!connectorAuthKinds.contains(auth)) fail(400, 'invalid_request');
    final displayName = string(data, 'displayName', fallback: name, max: 128);
    final enabled = boolean(data, 'enabled');
    final disabledTools = data['disabledTools'] == null
        ? <String>[]
        : (data['disabledTools'] as List).isEmpty
        ? <String>[]
        : strings(data['disabledTools']);
    final scopes = data['oauthScopes'];
    if (scopes != null && (scopes is! String || scopes.length > 1024)) {
      fail(400, 'invalid_request');
    }
    final clientId = data['oauthClientId'];
    if (clientId != null && (clientId is! String || clientId.length > 512)) {
      fail(400, 'invalid_request');
    }
    Map<String, Object?>? access;
    if (ownerId == null) {
      final value = data['access'] ?? {'allUsers': true, 'userIds': <String>[]};
      if (value is! Map<String, Object?>) fail(400, 'invalid_request');
      final userIds = value['userIds'] ?? <String>[];
      access = {
        'allUsers': boolean(value, 'allUsers'),
        'userIds': userIds is List && userIds.isEmpty
            ? <String>[]
            : strings(userIds),
      };
    }
    final connectorId = id ?? newId();
    final secret = old == null ? <String, Object?>{} : await _secrets(old);
    if (changes.containsKey('token')) {
      secret['token'] = string(changes, 'token', max: 8192).trim();
    }
    if (changes.containsKey('headers')) {
      final headers = changes['headers'];
      if (headers is! Map<String, Object?> || headers.length > 20) {
        fail(400, 'invalid_request');
      }
      for (final entry in headers.entries) {
        final key = entry.key.toLowerCase();
        if (!RegExp(r'^[A-Za-z0-9-]{1,64}$').hasMatch(entry.key) ||
            _forbiddenHeaders.contains(key) ||
            key.startsWith('mcp-') ||
            entry.value is! String ||
            (entry.value as String).length > 8192 ||
            (entry.value as String).contains(RegExp(r'[\r\n]'))) {
          fail(400, 'invalid_header');
        }
      }
      secret['headers'] = headers;
    }
    if (changes.containsKey('oauthClientSecret')) {
      secret['oauthClientSecret'] = string(
        changes,
        'oauthClientSecret',
        max: 4096,
      );
    }
    // A new address or client means earlier OAuth registrations and tokens
    // may not fit any more.
    final oauthChanged =
        old != null &&
        (old.url != uri.toString() ||
            old.data['oauthClientId'] != clientId ||
            old.auth != auth);
    if (oauthChanged) secret.remove('registered');
    final headerNames = [
      for (final key in ((secret['headers'] as Map?) ?? const {}).keys) '$key',
    ];
    final at = iso(now());
    final result = <String, Object?>{
      'id': connectorId,
      'name': name,
      'displayName': displayName,
      'url': uri.toString(),
      'auth': auth,
      'headerNames': headerNames,
      if (clientId is String && clientId.trim().isNotEmpty)
        'oauthClientId': clientId.trim(),
      if (scopes is String && scopes.trim().isNotEmpty)
        'oauthScopes': scopes.trim(),
      'enabled': enabled,
      'disabledTools': disabledTools,
      'source': ownerId == null ? 'admin' : 'user',
      'access': ?access,
      'status': oauthChanged ? null : old?.data['status'],
      'createdAt': old?.data['createdAt'] ?? at,
      'updatedAt': at,
    };
    final sealed = await _sealSecrets(connectorId, secret);
    // Recheck after encryption yields, as providers do.
    if (list(ownerId: ownerId).any((c) => c.name == name && c.id != id)) {
      fail(409, 'name_taken');
    }
    if (id != null) get(id, ownerId: ownerId);
    store.db.execute(
      '''INSERT INTO connectors (id, owner_id, name, data, secret, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name,
      data = excluded.data, secret = excluded.secret, updated_at = excluded.updated_at''',
      [connectorId, ownerId, name, jsonEncode(result), sealed, now(), now()],
    );
    if (oauthChanged) {
      store.db.execute('DELETE FROM connector_tokens WHERE connector_id = ?', [
        connectorId,
      ]);
    }
    _forget(connectorId);
    _announce(ownerId);
    return get(connectorId, ownerId: ownerId);
  }

  void delete(String id, {String? ownerId}) {
    get(id, ownerId: ownerId);
    store.db.execute('DELETE FROM connectors WHERE id = ? AND owner_id IS ?', [
      id,
      ownerId,
    ]);
    _forget(id);
    _announce(ownerId);
  }

  void _announce(String? ownerId) {
    for (final user
        in ownerId == null ? store.users : [?store.userById(ownerId)]) {
      events.publish(user.id, 'connectors', {});
    }
  }

  void _setStatus(Connector connector, Map<String, Object?> status) {
    final current = store.db.select(
      'SELECT data FROM connectors WHERE id = ?',
      [connector.id],
    );
    if (current.isEmpty) return;
    final data = jsonDecode(current.first['data'] as String) as Map;
    data['status'] = {...status, 'checkedAt': iso(now())};
    store.db.execute('UPDATE connectors SET data = ? WHERE id = ?', [
      jsonEncode(data),
      connector.id,
    ]);
  }

  // --- Tokens --------------------------------------------------------------

  Future<Map<String, Object?>?> _token(Connector connector, User user) async {
    final rows = store.db.select(
      'SELECT secret FROM connector_tokens WHERE connector_id = ? AND user_id = ?',
      [connector.id, user.id],
    );
    if (rows.isEmpty) return null;
    try {
      return jsonDecode(
            await secrets.decrypt(
              rows.first['secret'] as String,
              'connector-token:${connector.id}:${user.id}',
            ),
          )
          as Map<String, Object?>;
    } on Object {
      return null;
    }
  }

  Future<void> _saveToken(
    Connector connector,
    User user,
    Map<String, Object?> value,
  ) async {
    final sealed = await secrets.encrypt(
      jsonEncode(value),
      'connector-token:${connector.id}:${user.id}',
    );
    store.db.execute(
      '''INSERT INTO connector_tokens (connector_id, user_id, secret, updated_at)
      VALUES (?, ?, ?, ?) ON CONFLICT(connector_id, user_id) DO UPDATE SET
      secret = excluded.secret, updated_at = excluded.updated_at''',
      [connector.id, user.id, sealed, now()],
    );
  }

  bool _connected(Connector connector, User user) => store.db.select(
    'SELECT 1 FROM connector_tokens WHERE connector_id = ? AND user_id = ?',
    [connector.id, user.id],
  ).isNotEmpty;

  void disconnect(Connector connector, User user) {
    store.db.execute(
      'DELETE FROM connector_tokens WHERE connector_id = ? AND user_id = ?',
      [connector.id, user.id],
    );
    _forget(connector.id, userId: user.id);
    events.publish(user.id, 'connectors', {});
  }

  /// The user's OAuth token, refreshed when it is about to expire (one
  /// refresh at a time per user and connector).
  Future<McpTokens?> _accessToken(
    Connector connector,
    User user, {
    bool force = false,
  }) async {
    final stored = await _token(connector, user);
    if (stored == null) return null;
    final tokens = McpTokens.fromJson(
      (stored['tokens'] as Map).cast<String, Object?>(),
    );
    if (!force && !tokens.expiringSoon) return tokens;
    if (tokens.refreshToken == null) return force ? null : tokens;
    final key = '${connector.id}:${user.id}';
    return _refreshing[key] ??= () async {
      try {
        final refreshed = await refreshMcpTokens(
          McpAuthServer.fromJson(
            (stored['server'] as Map).cast<String, Object?>(),
          ),
          _httpFor(connector),
          clientId: stored['clientId'] as String,
          clientSecret: stored['clientSecret'] as String?,
          refreshToken: tokens.refreshToken!,
        );
        await _saveToken(connector, user, {
          ...stored,
          'tokens': refreshed.toJson(),
        });
        return refreshed;
      } on Object {
        return null;
      } finally {
        unawaited(Future(() => _refreshing.remove(key)));
      }
    }();
  }

  // --- MCP -------------------------------------------------------------------

  http.Client _httpFor(Connector connector) =>
      connector.own && !settings.allowPrivate ? _guardedClient : _client;

  Future<Map<String, String>> _headers(Connector connector, User user) async {
    switch (connector.auth) {
      case 'bearer':
        final token = (await _secrets(connector))['token'];
        return token is String && token.isNotEmpty
            ? {'authorization': 'Bearer $token'}
            : {};
      case 'headers':
        final headers = (await _secrets(connector))['headers'];
        return headers is Map
            ? {for (final e in headers.entries) '${e.key}': '${e.value}'}
            : {};
      case 'oauth':
        final tokens = await _accessToken(connector, user);
        return tokens == null
            ? {}
            : {'authorization': 'Bearer ${tokens.accessToken}'};
    }
    return {};
  }

  McpClient _mcp(Connector connector, User user) {
    final key = '${connector.id}:${user.id}:${connector.updatedAt}';
    final existing = _clients[key];
    final client =
        existing?.client ??
        McpClient(
          Uri.parse(connector.url),
          client: _httpFor(connector),
          headers: () => _headers(connector, user),
          clientName: settings.data['serverName'] as String? ?? 'Tako Den',
        );
    _clients[key] = (client: client, used: DateTime.now());
    return client;
  }

  void _forget(String connectorId, {String? userId}) {
    final prefix = userId == null ? '$connectorId:' : '$connectorId:$userId:';
    for (final key in _clients.keys.toList()) {
      if (key.startsWith(prefix)) {
        unawaited(_clients.remove(key)!.client.close().catchError((_) {}));
      }
    }
    _toolCache.removeWhere((key, _) => key.startsWith(prefix));
  }

  void _sweep() {
    final cutoff = DateTime.now().subtract(_clientIdle);
    for (final key in _clients.keys.toList()) {
      if (_clients[key]!.used.isBefore(cutoff)) {
        unawaited(_clients.remove(key)!.client.close().catchError((_) {}));
      }
    }
  }

  /// Runs [action] with the user's client; an OAuth token the server
  /// refused is refreshed once.
  Future<T> _withClient<T>(
    Connector connector,
    User user,
    Future<T> Function(McpClient client) action,
  ) async {
    if (!connector.enabled) fail(409, 'connector_disabled');
    if (connector.auth == 'oauth' && !_connected(connector, user)) {
      fail(409, 'oauth_required');
    }
    try {
      return await action(_mcp(connector, user));
    } on McpException catch (e) {
      if (e.code != 'unauthorized' || connector.auth != 'oauth') rethrow;
      final refreshed = await _accessToken(connector, user, force: true);
      if (refreshed == null) {
        throw const McpException(
          'unauthorized',
          'The connector needs to be connected again.',
        );
      }
      _forget(connector.id, userId: user.id);
      return action(_mcp(connector, user));
    }
  }

  /// The connector's tools, cached for five minutes.
  Future<(List<McpTool>, McpServerInfo)> tools(
    Connector connector,
    User user, {
    bool refresh = false,
  }) async {
    final key = '${connector.id}:${user.id}:${connector.updatedAt}';
    final cached = _toolCache[key];
    if (!refresh &&
        cached != null &&
        DateTime.now().difference(cached.$1) < _toolsLifetime) {
      return (cached.$2, cached.$3);
    }
    try {
      final (info, tools) = await _withClient(connector, user, (client) async {
        final info = await client.connect();
        return (info, await client.listTools());
      });
      _toolCache[key] = (DateTime.now(), tools, info);
      _setStatus(connector, {
        'ok': true,
        'error': null,
        'serverName': info.name,
        'protocol': info.protocolVersion,
        'toolCount': tools.length,
      });
      return (tools, info);
    } on McpException catch (e) {
      _setStatus(connector, {
        'ok': false,
        'error': e.message,
        'serverName': null,
        'protocol': null,
        'toolCount': null,
      });
      rethrow;
    }
  }

  Future<McpCallResult> call(
    Connector connector,
    User user,
    String name,
    Map<String, Object?> arguments, {
    Future<void>? cancel,
  }) {
    if (connector.disabledTools.contains(name)) fail(404, 'not_found');
    return _withClient(
      connector,
      user,
      (client) => client.callTool(name, arguments, cancel: cancel),
    );
  }

  /// Use the existing scoped MCP transport and secret store. Unlike cloud
  /// Runs, a Connected decision is consumed immediately before one send;
  /// it cannot be reused for an OAuth retry or MCP session renewal.
  Future<McpCallResult> callConnected(
    Connector connector,
    User user,
    String name,
    Map<String, Object?> arguments,
    void Function() beforeDispatch,
  ) {
    if (!connector.enabled ||
        connector.disabledTools.contains(name) ||
        (connector.auth == 'oauth' && !_connected(connector, user))) {
      fail(403, 'scope_denied');
    }
    return _mcp(
      connector,
      user,
    ).callTool(name, arguments, beforeDispatch: beforeDispatch);
  }

  Future<Map<String, Object?>> test(Connector connector, User user) async {
    try {
      final (tools, info) = await this.tools(connector, user, refresh: true);
      return {
        'ok': true,
        'serverName': info.name,
        'protocol': info.protocolVersion,
        'tools': tools.length,
      };
    } on ApiException catch (e) {
      if (e.code == 'oauth_required') {
        return {
          'ok': false,
          'error': 'Connect your account first.',
          'oauthRequired': true,
        };
      }
      if (e.code == 'connector_disabled') {
        return {'ok': false, 'error': 'The connector is turned off.'};
      }
      rethrow;
    } on McpException catch (e) {
      return {
        'ok': false,
        'error': e.message,
        if (e.code == 'unauthorized' || e.code == 'forbidden')
          'oauthRequired': connector.auth == 'oauth',
      };
    }
  }

  Map<String, Object?> toJson(
    Connector connector,
    User user, {
    bool admin = false,
  }) {
    final data = connector.data;
    final connected = connector.auth == 'oauth'
        ? _connected(connector, user)
        : null;
    return {
      for (final entry in data.entries)
        if (!const {
          'oauthClientId',
          'oauthScopes',
          'access',
        }.contains(entry.key))
          entry.key: entry.value,
      'hasToken': connector.auth == 'bearer' && connector.secret.isNotEmpty,
      'oauth': connector.auth != 'oauth'
          ? null
          : {
              'connected': connected,
              'hasClientId': data['oauthClientId'] is String,
              'scopes': data['oauthScopes'],
              'expiresAt': null,
            },
      if (admin || connector.own) 'oauthClientId': data['oauthClientId'],
      if (admin || connector.own) 'oauthScopes': data['oauthScopes'],
      if (admin && !connector.own) 'access': connector.access,
      'ready': connector.enabled && (connected ?? true),
    };
  }

  // --- Tools for runs -------------------------------------------------------

  /// The tools of [user]'s ready connectors ([ids] null: all of them) for a
  /// run. A connector that fails is left out with a note for the model.
  Future<RunToolset> toolset(User user, List<String>? ids) async {
    final chosen = [
      for (final connector in visible(user))
        if (connector.enabled &&
            (ids == null || ids.contains(connector.id)) &&
            (connector.auth != 'oauth' || _connected(connector, user)))
          connector,
    ];
    final tools = <RunTool>[];
    final notes = <String>[];
    final used = <String>[];
    final names = <String>{};
    await Future.wait([
      for (final connector in chosen)
        () async {
          try {
            final (list, info) = await this
                .tools(connector, user)
                .timeout(const Duration(seconds: 20));
            used.add(connector.id);
            final instructions = info.instructions?.trim();
            if (instructions != null && instructions.isNotEmpty) {
              notes.add(
                'Connector ${connector.displayName}: ${_clip(instructions, 1500)}',
              );
            }
            for (final tool in list) {
              if (connector.disabledTools.contains(tool.name)) continue;
              tools.add(
                _ConnectorTool(
                  this,
                  connector,
                  user,
                  tool,
                  modelToolName(connector.name, tool.name, names),
                ),
              );
            }
          } on Object catch (e) {
            notes.add(
              'Connector ${connector.displayName} is unavailable right now'
              '${e is McpException ? ': ${e.message}' : ''}.',
            );
          }
        }(),
    ]);
    return RunToolset(tools: tools, connectorIds: used, notes: notes);
  }

  // --- OAuth -----------------------------------------------------------------

  /// Starts connecting [user]'s account to [connector]: discovers its
  /// authorization server, picks the client identity and returns the URL
  /// for the browser, with a cookie that binds the flow to that browser.
  Future<Response> startOAuth(
    Request request,
    Connector connector,
    User user,
    Map<String, Object?> body,
  ) async {
    if (connector.auth != 'oauth') fail(400, 'oauth_unsupported');
    final returnPath = localReturn(
      body['return'] is String ? body['return'] as String : '/settings',
    );
    final publicUrl = settings.publicUrl;
    final base = publicUrl ?? request.requestedUri.origin;
    final redirectUri = '$base/v1/connectors/oauth/callback';
    final client = _httpFor(connector);
    final McpAuthServer server;
    try {
      server = await discoverMcpAuth(Uri.parse(connector.url), client);
    } on McpException catch (e) {
      fail(
        400,
        e.code == 'oauth_unsupported' ? 'oauth_unsupported' : 'oauth_failed',
      );
    }
    final secret = await _secrets(connector);
    String clientId;
    String? clientSecret;
    final configured = connector.data['oauthClientId'];
    final registered = secret['registered'];
    if (configured is String && configured.isNotEmpty) {
      clientId = configured;
      clientSecret = secret['oauthClientSecret'] as String?;
    } else if (server.clientIdMetadataDocumentSupported &&
        publicUrl != null &&
        publicUrl.startsWith('https://')) {
      clientId = '$publicUrl/v1/connectors/oauth/client.json';
    } else if (registered is Map &&
        registered['issuer'] == server.issuer.toString() &&
        registered['redirectUri'] == redirectUri) {
      clientId = registered['clientId'] as String;
      clientSecret = registered['clientSecret'] as String?;
    } else if (server.registrationEndpoint != null) {
      try {
        final created = await registerMcpClient(
          server,
          client,
          redirectUri: redirectUri,
          clientName: settings.data['serverName'] as String? ?? 'Tako Den',
          clientUri: publicUrl,
        );
        clientId = created.clientId;
        clientSecret = created.clientSecret;
      } on McpException {
        fail(400, 'oauth_failed');
      }
      final fresh = get(connector.id, ownerId: connector.ownerId);
      final values = await _secrets(fresh)
        ..['registered'] = {
          'issuer': server.issuer.toString(),
          'redirectUri': redirectUri,
          'clientId': clientId,
          'clientSecret': ?clientSecret,
        };
      store.db.execute('UPDATE connectors SET secret = ? WHERE id = ?', [
        await _sealSecrets(connector.id, values),
        connector.id,
      ]);
    } else {
      fail(400, 'oauth_unsupported');
    }
    final verifier = pkceVerifier();
    final state = grants.create('connector_oauth', {
      'connectorId': connector.id,
      'ownerId': connector.ownerId,
      'verifier': verifier,
      'redirectUri': redirectUri,
      'clientId': clientId,
      'clientSecret': clientSecret,
      'return': returnPath,
      'server': server.toJson(),
    }, userId: user.id);
    final url = mcpAuthorizationUrl(
      server,
      clientId: clientId,
      redirectUri: redirectUri,
      state: state,
      codeChallenge: pkceChallenge(verifier),
      scope: connector.data['oauthScopes'] as String? ?? server.scope,
    );
    return json({'url': url.toString()}).change(
      headers: {
        'set-cookie':
            'tako_connector=${digest(state)}; HttpOnly; SameSite=Lax; '
            'Path=/v1/connectors/oauth; Max-Age=600'
            '${base.startsWith('https:') ? '; Secure' : ''}',
      },
    );
  }

  /// The authorization server sends the browser back here.
  Future<Response> finishOAuth(Request request) async {
    final query = request.url.queryParameters;
    final state = query['state'] ?? '';
    final cookie =
        (request.headers['cookie'] ?? '')
            .split(';')
            .map((c) => c.trim())
            .where((c) => c.startsWith('tako_connector='))
            .firstOrNull
            ?.substring('tako_connector='.length) ??
        '';
    final grant = state.isEmpty
        ? null
        : grants.get('connector_oauth', state, consume: true);
    Response back(String path, Map<String, String> params) => Response.found(
      Uri(path: path, queryParameters: params).toString(),
      headers: {
        'cache-control': 'no-store',
        'referrer-policy': 'no-referrer',
        'set-cookie':
            'tako_connector=; HttpOnly; SameSite=Lax; Path=/v1/connectors/oauth; Max-Age=0',
      },
    );
    if (grant == null ||
        !constantTimeEquals(utf8.encode(cookie), utf8.encode(digest(state)))) {
      return back('/settings', {'connectorError': 'invalid_state'});
    }
    final returnPath = grant['return'] as String;
    final connectorId = grant['connectorId'] as String;
    final user = store.userById(grant['userId'] as String);
    if (user == null || user.disabled) {
      return back('/login', {'error': 'account_disabled'});
    }
    if (query['error'] != null || query['code'] == null) {
      return back(returnPath, {
        'connector': connectorId,
        'connectorError': 'access_denied',
      });
    }
    final Connector connector;
    try {
      connector = visibleConnector(user, connectorId);
    } on ApiException {
      return back(returnPath, {'connectorError': 'not_found'});
    }
    try {
      final server = McpAuthServer.fromJson(
        (grant['server'] as Map).cast<String, Object?>(),
      );
      // Checks the response came from the server the flow started with
      // (RFC 9207) before the code is used.
      final code = mcpAuthorizationCode(server, query);
      final tokens = await exchangeMcpCode(
        server,
        _httpFor(connector),
        clientId: grant['clientId'] as String,
        clientSecret: grant['clientSecret'] as String?,
        code: code,
        codeVerifier: grant['verifier'] as String,
        redirectUri: grant['redirectUri'] as String,
      );
      await _saveToken(connector, user, {
        'tokens': tokens.toJson(),
        'server': server.toJson(),
        'clientId': grant['clientId'],
        'clientSecret': grant['clientSecret'],
      });
      _forget(connector.id, userId: user.id);
      events.publish(user.id, 'connectors', {});
      return back(returnPath, {'connector': connectorId, 'connected': '1'});
    } on Object {
      return back(returnPath, {
        'connector': connectorId,
        'connectorError': 'oauth_failed',
      });
    }
  }

  /// The client ID metadata document authorization servers may fetch.
  Response clientMetadata() {
    final publicUrl = settings.publicUrl;
    if (publicUrl == null || !publicUrl.startsWith('https://')) {
      fail(404, 'not_found');
    }
    return Response.ok(
      jsonEncode({
        'client_id': '$publicUrl/v1/connectors/oauth/client.json',
        'client_name': settings.data['serverName'],
        'client_uri': publicUrl,
        'redirect_uris': ['$publicUrl/v1/connectors/oauth/callback'],
        'grant_types': ['authorization_code', 'refresh_token'],
        'response_types': ['code'],
        'token_endpoint_auth_method': 'none',
      }),
      headers: {
        'content-type': 'application/json',
        'cache-control': 'public, max-age=3600',
      },
    );
  }

  // --- Routes ----------------------------------------------------------------

  /// `/v1/connectors/…` and `/v1/me/connectors/…`, or null for other paths.
  Future<Response?> route(Request request, User user) async {
    final parts = request.url.pathSegments;
    final method = request.method;
    if (parts.length >= 3 && parts[1] == 'me' && parts[2] == 'connectors') {
      if (user.permissions['ownConnectors'] != true) fail(403, 'forbidden');
      return manage(request, parts.skip(3).toList(), user, ownerId: user.id);
    }
    if (parts.length < 2 || parts[1] != 'connectors') return null;
    if (parts.length == 2 && method == 'GET') {
      return json({
        'connectors': [
          for (final connector in visible(user)) toJson(connector, user),
        ],
      });
    }
    if (parts.length < 4) return null;
    final connector = visibleConnector(user, parts[2]);
    switch ((method, parts.sublist(3).join('/'))) {
      case ('GET', 'tools'):
        try {
          final (tools, _) = await this.tools(
            connector,
            user,
            refresh: request.url.queryParameters['refresh'] == '1',
          );
          final names = <String>{};
          return json({
            'tools': [
              for (final tool in tools)
                {
                  ...tool.toJson(),
                  'readOnly': tool.readOnly,
                  'enabled': !connector.disabledTools.contains(tool.name),
                  'modelName': modelToolName(connector.name, tool.name, names),
                },
            ],
          });
        } on McpException catch (e) {
          return error(502, 'connector_failed', message: e.message);
        }
      case ('POST', 'call'):
        final data = await body(request, max: 4 * 1024 * 1024);
        final name = string(data, 'name', max: 256);
        final arguments = data['arguments'] ?? <String, Object?>{};
        if (arguments is! Map<String, Object?>) fail(400, 'invalid_request');
        try {
          final result = await call(connector, user, name, arguments);
          return json(result.toJson());
        } on McpException catch (e) {
          return error(502, 'connector_failed', message: e.message);
        }
      case ('POST', 'oauth/start'):
        return startOAuth(request, connector, user, await body(request));
      case ('DELETE', 'oauth'):
        disconnect(connector, user);
        return json({'ok': true});
    }
    return null;
  }

  /// Create, change, delete and test: the user's own connectors
  /// ([ownerId]) or, for administrators, the shared ones.
  Future<Response> manage(
    Request request,
    List<String> parts,
    User user, {
    String? ownerId,
  }) async {
    final method = request.method;
    final id = parts.isNotEmpty ? parts.first : null;
    final admin = ownerId == null;
    if (parts.length == 2 && parts[1] == 'test' && method == 'POST') {
      return json(await test(get(id!, ownerId: ownerId), user));
    }
    if (parts.length > 1) fail(404, 'not_found');
    if (method == 'GET' && id == null) {
      return json({
        'connectors': [
          for (final connector in list(ownerId: ownerId))
            toJson(connector, user, admin: admin),
        ],
      });
    }
    if ((method == 'POST' && id == null) || (method == 'PATCH' && id != null)) {
      final saved = await save(
        await body(request, max: 256 * 1024),
        ownerId: ownerId,
        id: id,
      );
      return json(toJson(saved, user, admin: admin));
    }
    if (method == 'DELETE' && id != null) {
      delete(id, ownerId: ownerId);
      return json({'ok': true});
    }
    fail(404, 'not_found');
  }

  Future<void> close() async {
    _sweeper.cancel();
    for (final entry in _clients.values) {
      await entry.client.close().catchError((_) {});
    }
    _clients.clear();
    if (_ownsClients) {
      _client.close();
      _guardedClient.close();
    }
  }
}

final class _ConnectorTool implements RunTool {
  _ConnectorTool(
    this.connectors,
    this.connector,
    this.user,
    this.tool,
    this.modelName,
  );
  final Connectors connectors;
  final Connector connector;
  final User user;
  final McpTool tool;
  @override
  final String modelName;

  @override
  String get description {
    final title = tool.title?.trim();
    final text = [
      if (title != null && title.isNotEmpty && title != tool.name) title,
      if (tool.description.trim().isNotEmpty) tool.description.trim(),
      '(${connector.displayName} connector)',
    ].join('\n');
    return _clip(text, 2000);
  }

  @override
  Map<String, Object?> get parameters {
    final schema = {...tool.inputSchema}..remove(r'$schema');
    schema['type'] = 'object';
    schema['properties'] ??= <String, Object?>{};
    return schema;
  }

  @override
  Future<ToolOutcome> call(
    Map<String, Object?> arguments,
    Future<void> cancel,
  ) async {
    try {
      final result = await connectors.call(
        connector,
        user,
        tool.name,
        arguments,
        cancel: cancel,
      );
      return (text: result.text, isError: result.isError);
    } on McpException catch (e) {
      return (
        text: jsonEncode({'error': e.code, 'message': e.message}),
        isError: true,
      );
    } on ApiException catch (e) {
      return (text: jsonEncode({'error': e.code}), isError: true);
    }
  }
}

/// `<connector>__<tool>` with characters models refuse replaced, at most 64
/// long; a short hash keeps cut or clashing names apart. [taken] collects
/// the names used so far.
String modelToolName(String connector, String tool, Set<String> taken) {
  final raw = '${connector}__$tool';
  var name = raw.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  final hash = sha256.convert(utf8.encode(raw)).toString().substring(0, 6);
  if (name.length > 64) name = '${name.substring(0, 57)}_$hash';
  if (taken.contains(name)) {
    name = '${name.substring(0, name.length.clamp(0, 57))}_$hash';
  }
  taken.add(name);
  return name;
}

String _clip(String value, int length) =>
    value.length <= length ? value : '${value.substring(0, length)}…';
