import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Returns a `tools/call` result, or throws [FakeRpcError].
typedef FakeToolHandler =
    FutureOr<Map<String, Object?>> Function(
      String name,
      Map<String, Object?> arguments,
    );

/// Thrown by a [FakeMcpServer.callHandler] to answer with a JSON-RPC error.
final class FakeRpcError implements Exception {
  const FakeRpcError(this.code, this.message);
  final int code;
  final String message;
}

/// One HTTP request the fake received.
final class FakeCall {
  FakeCall(
    this.method,
    this.url,
    Map<String, String> headers,
    this.body, {
    required this.followRedirects,
  }) : headers = {
         for (final MapEntry(:key, :value) in headers.entries)
           key.toLowerCase(): value,
       };

  final String method;
  final Uri url;

  /// Lowercase names.
  final Map<String, String> headers;
  final String body;
  final bool followRedirects;

  Object? get json {
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }

  Map<String, String> get form => Uri.splitQueryString(body);
}

/// `echo` repeats its `text`, `add` sums `a` and `b`, `boom` fails.
const defaultFakeTools = <Map<String, Object?>>[
  {
    'name': 'echo',
    'title': 'Echo',
    'description': 'Returns its text.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'text': {'type': 'string'},
      },
      'required': ['text'],
    },
    'annotations': {'readOnlyHint': true},
  },
  {
    'name': 'add',
    'description': 'Adds two numbers.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'a': {'type': 'number'},
        'b': {'type': 'number'},
      },
      'required': ['a', 'b'],
    },
  },
  {
    'name': 'boom',
    'description': 'Always fails.',
    'inputSchema': {'type': 'object', 'properties': <String, Object?>{}},
  },
];

/// An in-memory MCP server, with an OAuth authorization server at
/// `https://auth.test`, reached through [client]. Modern (stateless) by
/// default; `modern: false` gives a legacy server with `initialize` and
/// sessions.
final class FakeMcpServer {
  FakeMcpServer({
    this.modern = true,
    this.sse = false,
    this.requireToken,
    this.tools = defaultFakeTools,
    this.pageSize = 0,
    List<String>? supportedVersions,
    this.legacySessions = true,
    this.legacyVersion,
    this.callHandler,
    this.expireSessionsAfter,
    this.failWith,
    this.host = 'mcp.test',
    this.registrationSecret,
    this.tokenAuthMethods = const [
      'none',
      'client_secret_basic',
      'client_secret_post',
    ],
    this.rotateRefreshTokens = false,
  }) : supportedVersions = supportedVersions ?? ['2026-07-28'];

  /// The `server/discover` era; false for `initialize` and sessions.
  final bool modern;

  /// Answer with SSE: a notification before each result and, on legacy
  /// `tools/call` streams, a `ping` (id `ping-1`) and a `roots/list`
  /// (id `roots-1`) request as well.
  final bool sse;

  /// When set, MCP requests need `Authorization: Bearer <requireToken>`,
  /// which is also the token the token endpoint issues.
  final String? requireToken;
  final List<Map<String, Object?>> tools;

  /// Tools per `tools/list` page; 0 lists them all at once.
  final int pageSize;

  /// Modern versions accepted; tests may change it to "upgrade" the server.
  List<String> supportedVersions;

  /// Legacy servers issue session ids unless this is false.
  final bool legacySessions;

  /// What a legacy server answers `initialize` with; the client's version
  /// when null.
  final String? legacyVersion;

  FakeToolHandler? callHandler;

  /// Legacy sessions serve this many requests, then answer 404.
  int? expireSessionsAfter;

  /// Every request to the MCP endpoint gets this response.
  http.Response? failWith;

  final String host;

  /// Dynamic registration hands out this client secret when set.
  final String? registrationSecret;
  final List<String> tokenAuthMethods;

  /// Refresh responses carry a new refresh token when true.
  final bool rotateRefreshTokens;

  /// Decoded JSON-RPC messages posted to the MCP endpoint, in order.
  final received = <Map<String, Object?>>[];

  /// Every HTTP request, to any host, in order.
  final calls = <FakeCall>[];

  /// Legacy sessions started by `initialize`.
  int sessions = 0;

  /// Sessions ended with DELETE.
  final deleted = <String>[];

  /// Requests whose abort trigger fired.
  int aborts = 0;

  /// Dynamic client registration request bodies.
  final registrations = <Map<String, Object?>>[];

  Uri get url => Uri.parse('https://$host/mcp');
  String get resource => 'https://$host/mcp';
  String get resourceMetadataUrl =>
      'https://$host/.well-known/oauth-protected-resource/mcp';
  String get accessToken => requireToken ?? 'fake-access-token';

  Map<String, Object?> get resourceMetadata => {
    'resource': resource,
    'authorization_servers': ['https://auth.test'],
    'scopes_supported': ['tools'],
    'bearer_methods_supported': ['header'],
  };

  Map<String, Object?> get authorizationServerMetadata => {
    'issuer': 'https://auth.test',
    'authorization_endpoint': 'https://auth.test/authorize',
    'token_endpoint': 'https://auth.test/token',
    'registration_endpoint': 'https://auth.test/register',
    'response_types_supported': ['code'],
    'grant_types_supported': ['authorization_code', 'refresh_token'],
    'code_challenge_methods_supported': ['S256'],
    'token_endpoint_auth_methods_supported': tokenAuthMethods,
    'scopes_supported': ['tools', 'offline_access'],
    'authorization_response_iss_parameter_supported': true,
  };

  final _sessionUse = <String, int>{};
  final _clients = <String, ({String? secret, List<String> redirects})>{};
  final _codes =
      <
        String,
        ({String challenge, String clientId, String redirectUri, String? scope})
      >{};
  final _refreshTokens = <String>{};
  var _issued = 0;
  final _waiters =
      <
        ({
          bool Function(Map<String, Object?>) test,
          Completer<Map<String, Object?>> done,
        })
      >[];

  /// A client that routes `mcp.test` (or [host]) and `auth.test` here and
  /// answers 404 for every other host.
  http.Client client() => MockClient.streaming(handle);

  Future<http.StreamedResponse> handle(
    http.BaseRequest request, [
    http.ByteStream? body,
  ]) async {
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.then((_) => aborts++));
    }
    final bytes = body != null
        ? await body.toBytes()
        : request is http.Request
        ? request.bodyBytes
        : const <int>[];
    final call = FakeCall(
      request.method,
      request.url,
      request.headers,
      utf8.decode(bytes, allowMalformed: true),
      followRedirects: request.followRedirects,
    );
    calls.add(call);
    final url = request.url;
    if (url.host == host) {
      if (url.path == '/mcp') return _mcp(call);
      if (call.method == 'GET' &&
          url.path == '/.well-known/oauth-protected-resource/mcp') {
        return _json(resourceMetadata);
      }
    }
    if (url.host == 'auth.test') {
      switch ((call.method, url.path)) {
        case ('GET', '/.well-known/oauth-authorization-server'):
          return _json(authorizationServerMetadata);
        case ('POST', '/register'):
          return _register(call);
        case ('POST', '/token'):
          return _token(call);
      }
    }
    return _json({'error': 'not_found'}, status: 404);
  }

  /// The first received message matching [test], earlier ones included; for
  /// messages a client sends on the side, such as ping answers.
  Future<Map<String, Object?>> waitFor(
    bool Function(Map<String, Object?> message) test,
  ) {
    for (final message in received) {
      if (test(message)) return Future.value(message);
    }
    final done = Completer<Map<String, Object?>>();
    _waiters.add((test: test, done: done));
    return done.future;
  }

  /// Plays a user approving [authorizationUrl]: returns the redirect back to
  /// the client with a one-time code, the state and RFC 9207 `iss`.
  Uri authorize(Uri authorizationUrl) {
    final query = authorizationUrl.queryParameters;
    final clientId = query['client_id'] ?? '';
    final client = _client(clientId);
    final redirect = query['redirect_uri'] ?? '';
    final challenge = query['code_challenge'] ?? '';
    if (authorizationUrl.host != 'auth.test' ||
        authorizationUrl.path != '/authorize' ||
        client == null ||
        query['response_type'] != 'code' ||
        query['code_challenge_method'] != 'S256' ||
        challenge.isEmpty ||
        query['resource'] != resource ||
        (client.redirects.isNotEmpty && !client.redirects.contains(redirect))) {
      throw StateError('The fake authorization server rejects this request.');
    }
    final code = 'code-${++_issued}';
    _codes[code] = (
      challenge: challenge,
      clientId: clientId,
      redirectUri: redirect,
      scope: query['scope'],
    );
    return Uri.parse(redirect).replace(
      queryParameters: {
        'code': code,
        'state': query['state'] ?? '',
        'iss': 'https://auth.test',
      },
    );
  }

  Future<http.StreamedResponse> _mcp(FakeCall call) async {
    if (failWith case final response?) {
      return http.StreamedResponse(
        http.ByteStream.fromBytes(response.bodyBytes),
        response.statusCode,
        headers: response.headers,
      );
    }
    if (requireToken != null &&
        call.headers['authorization'] != 'Bearer $requireToken') {
      return _json(
        _error(null, -32001, 'Unauthorized'),
        status: 401,
        headers: {
          'www-authenticate':
              'Bearer resource_metadata="$resourceMetadataUrl", scope="tools"',
        },
      );
    }
    if (call.method == 'DELETE' && !modern) {
      final session = call.headers['mcp-session-id'];
      if (session == null || _sessionUse.remove(session) == null) {
        return _empty(404);
      }
      deleted.add(session);
      return _empty(200);
    }
    if (call.method != 'POST') return _empty(405);
    final message = call.json;
    if (message is! Map<String, Object?>) {
      return _json(_error(null, -32700, 'Parse error'), status: 400);
    }
    received.add(message);
    for (final waiter in [..._waiters]) {
      if (waiter.test(message)) {
        _waiters.remove(waiter);
        waiter.done.complete(message);
      }
    }
    return modern ? _modern(call, message) : _legacy(call, message);
  }

  Future<http.StreamedResponse> _modern(
    FakeCall call,
    Map<String, Object?> message,
  ) async {
    final id = message['id'];
    final method = message['method'];
    if (method is! String || id == null) return _empty(202);
    final params = _map(message['params']);
    final version = _map(
      params['_meta'],
    )['io.modelcontextprotocol/protocolVersion'];
    if (call.headers['mcp-protocol-version'] != version ||
        call.headers['mcp-method'] != method) {
      return _json(_error(id, -32020, 'Headers do not match.'), status: 400);
    }
    if (version is! String || !supportedVersions.contains(version)) {
      return _json({
        'jsonrpc': '2.0',
        'id': id,
        'error': {
          'code': -32022,
          'message': 'Unsupported protocol version',
          'data': {'supported': supportedVersions, 'requested': version},
        },
      }, status: 400);
    }
    switch (method) {
      case 'server/discover':
        return _result(id, {
          'supportedVersions': supportedVersions,
          'capabilities': {'tools': <String, Object?>{}},
          '_meta': {
            'io.modelcontextprotocol/serverInfo': {
              'name': 'Fake MCP',
              'version': '1.0.0',
            },
          },
          'instructions': 'Use echo to repeat text.',
          'ttlMs': 0,
          'cacheScope': 'public',
        });
      case 'tools/list':
        return _result(id, _page(params['cursor']));
      case 'tools/call':
        final name = params['name'];
        if (_decodeHeader(call.headers['mcp-name']) != name ||
            !_paramHeadersMatch(call, name, params['arguments'])) {
          return _json(
            _error(id, -32020, 'Headers do not match.'),
            status: 400,
          );
        }
        return _call(id, params);
    }
    return _json(_error(id, -32601, 'Method not found'), status: 404);
  }

  Future<http.StreamedResponse> _legacy(
    FakeCall call,
    Map<String, Object?> message,
  ) async {
    final id = message['id'];
    final method = message['method'];
    final params = _map(message['params']);
    if (method == 'initialize') {
      sessions++;
      final session = legacySessions ? 'session-$sessions' : null;
      if (session != null) _sessionUse[session] = 0;
      return _result(
        id,
        {
          'protocolVersion': legacyVersion ?? params['protocolVersion'],
          'capabilities': {'tools': <String, Object?>{}},
          'serverInfo': {'name': 'Fake legacy MCP', 'version': '0.9.0'},
          'instructions': 'Use echo to repeat text.',
        },
        headers: {'mcp-session-id': ?session},
      );
    }
    final request = method is String && id != null;
    if (legacySessions) {
      final session = call.headers['mcp-session-id'];
      if (session == null) {
        return _json(
          _error(null, -32000, 'Bad Request: No valid session ID provided'),
          status: 400,
        );
      }
      final used = _sessionUse[session];
      final limit = expireSessionsAfter;
      if (used == null || (request && limit != null && used >= limit)) {
        _sessionUse.remove(session);
        return _json(_error(null, -32001, 'Session not found'), status: 404);
      }
      if (request) _sessionUse[session] = used + 1;
    }
    if (!request) return _empty(202);
    switch (method) {
      case 'tools/list':
        return _result(id, _page(params['cursor']));
      case 'tools/call':
        return _call(id, params);
    }
    return _json(_error(id, -32601, 'Method not found'));
  }

  Future<http.StreamedResponse> _call(
    Object? id,
    Map<String, Object?> params,
  ) async {
    final name = params['name'];
    final arguments = _map(params['arguments']);
    final handler = callHandler;
    try {
      final result = handler != null && name is String
          ? await handler(name, arguments)
          : _defaultCall(name, arguments);
      return _result(id, result, ask: !modern);
    } on FakeRpcError catch (e) {
      return _json(_error(id, e.code, e.message));
    }
  }

  static Map<String, Object?> _defaultCall(
    Object? name,
    Map<String, Object?> arguments,
  ) => switch (name) {
    'echo' => _textResult('${arguments['text']}'),
    'add' => _textResult(
      '${(arguments['a'] as num? ?? 0) + (arguments['b'] as num? ?? 0)}',
    ),
    'boom' => {..._textResult('Boom.'), 'isError': true},
    _ => throw FakeRpcError(-32602, 'Unknown tool: $name'),
  };

  static Map<String, Object?> _textResult(String text) => {
    'content': [
      {'type': 'text', 'text': text},
    ],
    'isError': false,
  };

  Map<String, Object?> _page(Object? cursor) {
    final start = cursor is String && cursor.startsWith('page-')
        ? int.parse(cursor.substring(5))
        : 0;
    final end = pageSize <= 0
        ? tools.length
        : min(start + pageSize, tools.length);
    return {
      'tools': tools.sublist(start, end),
      if (end < tools.length) 'nextCursor': 'page-$end',
    };
  }

  /// Top-level `x-mcp-header` arguments must arrive as `Mcp-Param-*`.
  bool _paramHeadersMatch(FakeCall call, Object? name, Object? arguments) {
    final tool = tools.where((t) => t['name'] == name).firstOrNull;
    final properties = _map(_map(tool?['inputSchema'])['properties']);
    for (final MapEntry(key: property, value: schema) in properties.entries) {
      if (schema is! Map || schema['x-mcp-header'] is! String) continue;
      final header = call
          .headers['mcp-param-${(schema['x-mcp-header'] as String).toLowerCase()}'];
      final value = arguments is Map ? arguments[property] : null;
      if (value == null ? header != null : _decodeHeader(header) != '$value') {
        return false;
      }
    }
    return true;
  }

  http.StreamedResponse _result(
    Object? id,
    Map<String, Object?> result, {
    Map<String, String> headers = const {},
    bool ask = false,
  }) {
    final response = {
      'jsonrpc': '2.0',
      'id': id,
      'result': {if (modern) 'resultType': 'complete', ...result},
    };
    if (!sse) return _json(response, headers: headers);
    return _events([
      {
        'jsonrpc': '2.0',
        'method': 'notifications/message',
        'params': {'level': 'info', 'data': 'Working on it.'},
      },
      if (ask) ...[
        {'jsonrpc': '2.0', 'id': 'ping-1', 'method': 'ping'},
        {'jsonrpc': '2.0', 'id': 'roots-1', 'method': 'roots/list'},
      ],
      response,
    ], headers: headers);
  }

  /// Legacy streams use CRLF and a priming event. The bytes go out in tiny
  /// chunks, so lines, CRLF pairs and UTF-8 sequences get cut anywhere.
  http.StreamedResponse _events(
    List<Map<String, Object?>> messages, {
    Map<String, String> headers = const {},
  }) {
    final end = modern ? '\n' : '\r\n';
    final text = StringBuffer(modern ? '' : 'id: 0${end}data:$end$end');
    for (final message in messages) {
      text.write('data: ${jsonEncode(message)}$end$end');
    }
    final bytes = utf8.encode(text.toString());
    return http.StreamedResponse(
      Stream.fromIterable([
        for (var i = 0; i < bytes.length; i += 7)
          bytes.sublist(i, min(i + 7, bytes.length)),
      ]),
      200,
      headers: {'content-type': 'text/event-stream', ...headers},
    );
  }

  http.StreamedResponse _register(FakeCall call) {
    final body = call.json;
    if (body is! Map<String, Object?> || body['redirect_uris'] is! List) {
      return _json({'error': 'invalid_client_metadata'}, status: 400);
    }
    registrations.add(body);
    final id = 'client-${registrations.length}';
    final secret = registrationSecret;
    _clients[id] = (
      secret: secret,
      redirects: [
        for (final uri in body['redirect_uris'] as List)
          if (uri is String) uri,
      ],
    );
    return _json({
      ...body,
      'client_id': id,
      'client_secret': ?secret,
    }, status: 201);
  }

  http.StreamedResponse _token(FakeCall call) {
    final form = call.form;
    var clientId = form['client_id'];
    var secret = form['client_secret'];
    final authorization = call.headers['authorization'];
    if (authorization != null && authorization.startsWith('Basic ')) {
      final pair = utf8.decode(base64.decode(authorization.substring(6)));
      final colon = pair.indexOf(':');
      clientId = Uri.decodeQueryComponent(pair.substring(0, colon));
      secret = Uri.decodeQueryComponent(pair.substring(colon + 1));
    }
    final client = clientId == null ? null : _client(clientId);
    if (client == null || client.secret != secret) {
      return _json({'error': 'invalid_client'}, status: 401);
    }
    if (form['resource'] != resource) {
      return _json({'error': 'invalid_target'}, status: 400);
    }
    switch (form['grant_type']) {
      case 'authorization_code':
        final grant = _codes.remove(form['code']);
        if (grant == null ||
            grant.clientId != clientId ||
            grant.redirectUri != form['redirect_uri'] ||
            _s256(form['code_verifier'] ?? '') != grant.challenge) {
          return _json({'error': 'invalid_grant'}, status: 400);
        }
        return _json({
          'access_token': accessToken,
          'token_type': 'Bearer',
          'expires_in': 3600,
          'refresh_token': _newRefreshToken(),
          'scope': grant.scope ?? 'tools',
        });
      case 'refresh_token':
        final old = form['refresh_token'];
        if (old == null || !_refreshTokens.contains(old)) {
          return _json({'error': 'invalid_grant'}, status: 400);
        }
        if (rotateRefreshTokens) _refreshTokens.remove(old);
        return _json({
          'access_token': accessToken,
          'token_type': 'bearer',
          'expires_in': 3600,
          if (rotateRefreshTokens) 'refresh_token': _newRefreshToken(),
        });
    }
    return _json({'error': 'unsupported_grant_type'}, status: 400);
  }

  /// Registered clients, or a Client ID Metadata Document URL as client id.
  ({String? secret, List<String> redirects})? _client(String id) =>
      _clients[id] ??
      (id.startsWith('https://')
          ? (secret: null, redirects: const <String>[])
          : null);

  String _newRefreshToken() {
    final token = 'refresh-${++_issued}';
    _refreshTokens.add(token);
    return token;
  }
}

Map<String, Object?> _error(Object? id, int code, String message) => {
  'jsonrpc': '2.0',
  'id': id,
  'error': {'code': code, 'message': message},
};

http.StreamedResponse _json(
  Object? body, {
  int status = 200,
  Map<String, String> headers = const {},
}) => http.StreamedResponse(
  http.ByteStream.fromBytes(utf8.encode(jsonEncode(body))),
  status,
  headers: {'content-type': 'application/json', ...headers},
);

http.StreamedResponse _empty(int status) =>
    http.StreamedResponse(http.ByteStream(const Stream.empty()), status);

Map<String, Object?> _map(Object? value) =>
    value is Map<String, Object?> ? value : const {};

String? _decodeHeader(String? value) {
  final match = value == null
      ? null
      : RegExp(r'^=\?base64\?(.*)\?=$').firstMatch(value);
  return match == null ? value : utf8.decode(base64.decode(match[1]!));
}

String _s256(String verifier) => base64Url
    .encode(sha256.convert(utf8.encode(verifier)).bytes)
    .replaceAll('=', '');
