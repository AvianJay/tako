import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'mcp.dart';

const _timeout = Duration(seconds: 15);
const _maxBytes = 1024 * 1024;

/// Where and how to authorize a connector: the MCP server's protected
/// resource metadata combined with its authorization server's metadata.
final class McpAuthServer {
  const McpAuthServer({
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.registrationEndpoint,
    this.clientIdMetadataDocumentSupported = false,
    this.scopesSupported = const [],
    this.tokenEndpointAuthMethods = const [],
    this.authorizationResponseIssParameterSupported = false,
    required this.resource,
    this.scope,
  });

  factory McpAuthServer.fromJson(Map<String, Object?> json) {
    String text(String key) => switch (json[key]) {
      final String value when value.isNotEmpty => value,
      _ => throw FormatException('MCP authorization data lacks $key.'),
    };
    return McpAuthServer(
      issuer: text('issuer'),
      authorizationEndpoint: Uri.parse(text('authorizationEndpoint')),
      tokenEndpoint: Uri.parse(text('tokenEndpoint')),
      registrationEndpoint: switch (json['registrationEndpoint']) {
        final String value => Uri.parse(value),
        _ => null,
      },
      clientIdMetadataDocumentSupported:
          json['clientIdMetadataDocumentSupported'] == true,
      scopesSupported: _strings(json['scopesSupported']),
      tokenEndpointAuthMethods: _strings(json['tokenEndpointAuthMethods']),
      authorizationResponseIssParameterSupported:
          json['authorizationResponseIssParameterSupported'] == true,
      resource: text('resource'),
      scope: _text(json['scope']),
    );
  }

  /// Verbatim from the metadata: issuer checks (RFC 8414, RFC 9207) compare
  /// plain strings, and [Uri] would normalize case, ports and escapes.
  final String issuer;
  final Uri authorizationEndpoint;
  final Uri tokenEndpoint;
  final Uri? registrationEndpoint;
  final bool clientIdMetadataDocumentSupported;

  /// The protected resource's `scopes_supported`: the spec's fallback when
  /// the challenge names no scope.
  final List<String> scopesSupported;
  final List<String> tokenEndpointAuthMethods;

  /// When true, an authorization response without `iss` must be rejected.
  final bool authorizationResponseIssParameterSupported;

  /// The RFC 8707 `resource` sent in every authorization and token request.
  final String resource;

  /// The challenge's scope, else [scopesSupported]; plus `offline_access`
  /// when the authorization server offers it, as background runs need
  /// refresh tokens.
  final String? scope;

  Map<String, Object?> toJson() => {
    'issuer': issuer,
    'authorizationEndpoint': '$authorizationEndpoint',
    'tokenEndpoint': '$tokenEndpoint',
    'registrationEndpoint': ?registrationEndpoint?.toString(),
    'clientIdMetadataDocumentSupported': clientIdMetadataDocumentSupported,
    'scopesSupported': scopesSupported,
    'tokenEndpointAuthMethods': tokenEndpointAuthMethods,
    'authorizationResponseIssParameterSupported':
        authorizationResponseIssParameterSupported,
    'resource': resource,
    'scope': ?scope,
  };
}

/// Tokens for one connector. They are secrets: never log or show them.
final class McpTokens {
  const McpTokens({
    required this.accessToken,
    this.refreshToken,
    this.expiresAt,
    this.scope,
    this.tokenType = 'Bearer',
  });

  factory McpTokens.fromJson(Map<String, Object?> json) {
    final access = json['accessToken'];
    if (access is! String || access.isEmpty) {
      throw const FormatException('MCP tokens lack an access token.');
    }
    return McpTokens(
      accessToken: access,
      refreshToken: _text(json['refreshToken']),
      expiresAt: switch (json['expiresAt']) {
        final String value => DateTime.tryParse(value),
        final int millis => DateTime.fromMillisecondsSinceEpoch(
          millis,
          isUtc: true,
        ),
        _ => null,
      },
      scope: _text(json['scope']),
      tokenType: _text(json['tokenType']) ?? 'Bearer',
    );
  }

  final String accessToken;
  final String? refreshToken;
  final DateTime? expiresAt;
  final String? scope;
  final String tokenType;

  /// True from 60 seconds before expiry, so a refresh lands before a request
  /// fails rather than after.
  bool get expiringSoon {
    final at = expiresAt;
    return at != null &&
        DateTime.now().add(const Duration(seconds: 60)).isAfter(at);
  }

  Map<String, Object?> toJson() => {
    'accessToken': accessToken,
    'refreshToken': ?refreshToken,
    'expiresAt': ?expiresAt?.toUtc().toIso8601String(),
    'scope': ?scope,
    'tokenType': tokenType,
  };
}

/// Probes [mcpUrl] without credentials (POST a JSON-RPC `server/discover`
/// request like McpClient would) to read a 401 challenge unless
/// [wwwAuthenticate] is given; reads protected resource metadata from the
/// challenge's `resource_metadata` URL, else the path-specific well-known URI,
/// else the root one; then authorization server metadata in the spec's order
/// (RFC 8414 with path insertion, OIDC with path insertion, OIDC path
/// appending; or the two root forms for issuers without a path). Requires
/// `code_challenge_methods_supported` to contain S256. Throws
/// McpException('oauth_unsupported', ...) when the server answers without
/// asking for authorization and has no metadata, or when the metadata is
/// unusable.
Future<McpAuthServer> discoverMcpAuth(
  Uri mcpUrl,
  http.Client client, {
  String? wwwAuthenticate,
}) async {
  final local = _localHttp(mcpUrl);
  var header = wwwAuthenticate;
  var asked = header != null;
  if (header == null) {
    final probe = await _probe(mcpUrl, client);
    asked = probe.status == 401 || probe.status == 403;
    header = probe.challenge;
  }
  final challenge = parseBearerChallenge(header ?? '');
  final candidates = <String>{
    if (_endpoint(challenge['resource_metadata'], local: local) case final url?)
      '$url',
    for (final url in _resourceMetadataUrls(mcpUrl)) '$url',
  };
  McpException? failure;
  for (final candidate in candidates) {
    final _Answer answer;
    try {
      answer = await _fetch(
        client,
        'GET',
        Uri.parse(candidate),
        who: 'The MCP server',
      );
    } on McpException catch (e) {
      failure ??= e;
      continue;
    }
    final metadata = answer.json;
    if (answer.status != 200 || metadata is! Map<String, Object?>) {
      if (answer.status >= 500) {
        failure ??= _failed(
          'The MCP server could not provide its authorization metadata.',
        );
      }
      continue;
    }
    final resource = _resource(metadata['resource'], mcpUrl);
    final issuers = _strings(metadata['authorization_servers']);
    if (resource == null || issuers.isEmpty) continue;
    final problems = <McpException>[];
    for (final issuer in issuers.take(5)) {
      try {
        return await _authServer(
          issuer,
          client,
          local: local,
          resource: resource,
          resourceScopes: _strings(metadata['scopes_supported']),
          challengeScope: _text(challenge['scope']),
        );
      } on McpException catch (e) {
        problems.add(e);
      }
    }
    throw problems.first;
  }
  throw failure ??
      McpException(
        'oauth_unsupported',
        asked
            ? 'The MCP server asks for authorization but publishes no usable '
                  'OAuth metadata.'
            : 'The MCP server does not ask for authorization.',
      );
}

/// RFC 7591. Sends redirect_uris, client_name, grant_types
/// [authorization_code, refresh_token], response_types [code],
/// token_endpoint_auth_method "none", and the `application_type` the spec
/// requires: "native" for a loopback redirect, else "web".
Future<({String clientId, String? clientSecret})> registerMcpClient(
  McpAuthServer server,
  http.Client client, {
  required String redirectUri,
  required String clientName,
  String? clientUri,
}) async {
  final endpoint = server.registrationEndpoint;
  if (endpoint == null) {
    throw const McpException(
      'oauth_unsupported',
      'The authorization server does not offer client registration.',
    );
  }
  final redirectHost = Uri.tryParse(redirectUri)?.host ?? '';
  final answer = await _fetch(
    client,
    'POST',
    _secure(endpoint),
    who: 'The authorization server',
    json: {
      'redirect_uris': [redirectUri],
      'client_name': clientName,
      'client_uri': ?clientUri,
      'grant_types': ['authorization_code', 'refresh_token'],
      'response_types': ['code'],
      'token_endpoint_auth_method': 'none',
      'application_type': _loopback(redirectHost) ? 'native' : 'web',
    },
  );
  if (answer.status == 200 || answer.status == 201) {
    if (answer.json case {'client_id': final String id} when id.isNotEmpty) {
      return (
        clientId: id,
        clientSecret: switch (answer.json) {
          {'client_secret': final String secret} when secret.isNotEmpty =>
            secret,
          _ => null,
        },
      );
    }
  }
  throw _refused(answer);
}

/// The authorization request, with PKCE S256 and the RFC 8707 resource.
/// [scope] defaults to [McpAuthServer.scope]; no scope is sent when neither
/// is set.
Uri mcpAuthorizationUrl(
  McpAuthServer server, {
  required String clientId,
  required String redirectUri,
  required String state,
  required String codeChallenge,
  String? scope,
}) {
  final scopes = scope ?? server.scope;
  final endpoint = server.authorizationEndpoint;
  return endpoint.replace(
    queryParameters: {
      ...endpoint.queryParameters,
      'response_type': 'code',
      'client_id': clientId,
      'redirect_uri': redirectUri,
      'state': state,
      'code_challenge': codeChallenge,
      'code_challenge_method': 'S256',
      'resource': server.resource,
      if (scopes != null && scopes.isNotEmpty) 'scope': scopes,
    },
  );
}

/// Checks the query of the redirect back from the authorization server and
/// returns its code. The spec requires this RFC 9207 issuer check before the
/// code goes to any token endpoint; comparing `state` stays with the caller.
String mcpAuthorizationCode(McpAuthServer server, Map<String, String> query) {
  final iss = query['iss'];
  if (iss == null
      ? server.authorizationResponseIssParameterSupported
      : iss != server.issuer) {
    throw const McpException(
      'oauth_failed',
      'The authorization response did not come from the expected '
          'authorization server.',
    );
  }
  if (query['error'] case final String error) {
    throw McpException('oauth_failed', _refusal(error));
  }
  final code = query['code'];
  if (code == null || code.isEmpty) {
    throw const McpException(
      'oauth_failed',
      'The authorization response has no code.',
    );
  }
  return code;
}

Future<McpTokens> exchangeMcpCode(
  McpAuthServer server,
  http.Client client, {
  required String clientId,
  String? clientSecret,
  required String code,
  required String codeVerifier,
  required String redirectUri,
}) => _tokens(
  server,
  client,
  clientId: clientId,
  clientSecret: clientSecret,
  form: {
    'grant_type': 'authorization_code',
    'code': code,
    'redirect_uri': redirectUri,
    'code_verifier': codeVerifier,
  },
);

/// A response without `refresh_token` keeps [refreshToken], which stays
/// valid (RFC 6749 section 6).
Future<McpTokens> refreshMcpTokens(
  McpAuthServer server,
  http.Client client, {
  required String clientId,
  String? clientSecret,
  required String refreshToken,
}) => _tokens(
  server,
  client,
  clientId: clientId,
  clientSecret: clientSecret,
  form: {'grant_type': 'refresh_token', 'refresh_token': refreshToken},
  refreshToken: refreshToken,
);

/// 32 random bytes as base64url without padding: 43 characters.
String pkceVerifier() {
  final random = Random.secure();
  return _base64Url([for (var i = 0; i < 32; i++) random.nextInt(256)]);
}

/// The S256 code challenge (RFC 7636 section 4.2).
String pkceChallenge(String verifier) =>
    _base64Url(sha256.convert(utf8.encode(verifier)).bytes);

/// Parameters of a `Bearer` challenge (resource_metadata, scope, error, ...);
/// quoted strings unescaped; scheme matched case-insensitively. Other
/// schemes and later Bearer challenges in the same header are skipped.
Map<String, String> parseBearerChallenge(String header) {
  final result = <String, String>{};
  var i = 0;
  var scheme = '';
  var bearers = 0;
  var afterScheme = false;

  bool space(int at) =>
      at < header.length && (header[at] == ' ' || header[at] == '\t');

  String token() {
    final start = i;
    while (i < header.length && _tokenChar(header.codeUnitAt(i))) {
      i++;
    }
    return header.substring(start, i);
  }

  String quoted() {
    final value = StringBuffer();
    for (i++; i < header.length; i++) {
      if (header[i] == '"') {
        i++;
        break;
      }
      if (header[i] == r'\' && i + 1 < header.length) i++;
      value.write(header[i]);
    }
    return value.toString();
  }

  while (i < header.length) {
    while (space(i)) {
      i++;
    }
    if (i >= header.length) break;
    if (header[i] == ',') {
      i++;
      afterScheme = false;
      continue;
    }
    final name = token();
    if (name.isEmpty) {
      i++; // A character that cannot start anything here.
      continue;
    }
    while (space(i)) {
      i++;
    }
    var equals = i;
    while (equals < header.length && header[equals] == '=') {
      equals++;
    }
    var next = equals;
    while (space(next)) {
      next++;
    }
    if (equals - i == 1 && next < header.length && header[next] != ',') {
      i = next;
      final value = header[i] == '"' ? quoted() : token();
      if (scheme == 'bearer' && bearers == 1) {
        result.putIfAbsent(name.toLowerCase(), () => value);
      }
      afterScheme = false;
    } else if (equals > i || afterScheme) {
      i = equals; // token68 credentials of the previous scheme
      afterScheme = false;
    } else {
      scheme = name.toLowerCase();
      if (scheme == 'bearer') bearers++;
      afterScheme = true;
    }
  }
  return result;
}

/// RFC 9110 tchar, plus `/` so token68 values parse as one word.
bool _tokenChar(int unit) =>
    (unit >= 0x30 && unit <= 0x39) ||
    (unit >= 0x41 && unit <= 0x5a) ||
    (unit >= 0x61 && unit <= 0x7a) ||
    r"!#$%&'*+-.^_`|~/".codeUnits.contains(unit);

Future<({int status, String? challenge})> _probe(
  Uri mcpUrl,
  http.Client client,
) async {
  final version = mcpModernVersions.first;
  final answer = await _fetch(
    client,
    'POST',
    mcpUrl,
    who: 'The MCP server',
    headers: {
      'Accept': 'application/json, text/event-stream',
      'MCP-Protocol-Version': version,
      'Mcp-Method': 'server/discover',
    },
    json: {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'server/discover',
      'params': {
        '_meta': {
          'io.modelcontextprotocol/protocolVersion': version,
          'io.modelcontextprotocol/clientInfo': {
            'name': 'Tako Den',
            'version': '0.3.0',
          },
          'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
        },
      },
    },
    // Only the status and challenge matter; an open server may even answer
    // with a stream.
    readBody: false,
  );
  return (status: answer.status, challenge: answer.headers['www-authenticate']);
}

Future<McpAuthServer> _authServer(
  String issuer,
  http.Client client, {
  required bool local,
  required String resource,
  required List<String> resourceScopes,
  required String? challengeScope,
}) async {
  final issuerUrl = _endpoint(issuer, local: local);
  if (issuerUrl == null || issuerUrl.hasQuery) {
    throw const McpException(
      'oauth_unsupported',
      'The authorization server address is not usable.',
    );
  }
  Map<String, Object?>? metadata;
  McpException? failure;
  for (final url in _authServerMetadataUrls(issuerUrl)) {
    try {
      final answer = await _fetch(
        client,
        'GET',
        url,
        who: 'The authorization server',
      );
      // RFC 8414 3.3: metadata naming another issuer must not be used.
      if (answer.json case final Map<String, Object?> document
          when answer.status == 200 &&
              _sameIssuer(document['issuer'], issuer)) {
        metadata = document;
        break;
      }
      if (answer.status >= 500) {
        failure ??= _failed(
          'The authorization server could not provide its metadata.',
        );
      }
    } on McpException catch (e) {
      failure ??= e;
    }
  }
  if (metadata == null) {
    throw failure ??
        const McpException(
          'oauth_unsupported',
          'The authorization server publishes no usable metadata.',
        );
  }
  if (!_strings(
    metadata['code_challenge_methods_supported'],
  ).contains('S256')) {
    throw const McpException(
      'oauth_unsupported',
      'The authorization server does not offer PKCE with S256, which MCP '
          'requires.',
    );
  }
  final authorize = _endpoint(metadata['authorization_endpoint'], local: local);
  final token = _endpoint(metadata['token_endpoint'], local: local);
  if (authorize == null || token == null) {
    throw const McpException(
      'oauth_unsupported',
      'The authorization server metadata has no usable https endpoints.',
    );
  }
  var scope =
      challengeScope ??
      (resourceScopes.isEmpty ? null : resourceScopes.join(' '));
  if (scope != null &&
      _strings(metadata['scopes_supported']).contains('offline_access') &&
      !scope.split(' ').contains('offline_access')) {
    scope = '$scope offline_access';
  }
  return McpAuthServer(
    issuer: metadata['issuer'] as String,
    authorizationEndpoint: authorize,
    tokenEndpoint: token,
    registrationEndpoint: _endpoint(
      metadata['registration_endpoint'],
      local: local,
    ),
    clientIdMetadataDocumentSupported:
        metadata['client_id_metadata_document_supported'] == true,
    scopesSupported: resourceScopes,
    tokenEndpointAuthMethods: _strings(
      metadata['token_endpoint_auth_methods_supported'],
    ),
    authorizationResponseIssParameterSupported:
        metadata['authorization_response_iss_parameter_supported'] == true,
    resource: resource,
    scope: scope,
  );
}

Future<McpTokens> _tokens(
  McpAuthServer server,
  http.Client client, {
  required String clientId,
  required String? clientSecret,
  required Map<String, String> form,
  String? refreshToken,
}) async {
  final methods = server.tokenEndpointAuthMethods;
  // RFC 8414 defaults to client_secret_basic when the list is absent.
  final basic =
      clientSecret != null &&
          (methods.isEmpty || methods.contains('client_secret_basic'))
      ? 'Basic ${base64.encode(utf8.encode('${Uri.encodeQueryComponent(clientId)}:${Uri.encodeQueryComponent(clientSecret)}'))}'
      : null;
  final answer = await _fetch(
    client,
    'POST',
    _secure(server.tokenEndpoint),
    who: 'The authorization server',
    headers: {'Authorization': ?basic},
    form: {
      ...form,
      'resource': server.resource,
      if (basic == null) 'client_id': clientId,
      if (basic == null && clientSecret != null) 'client_secret': clientSecret,
    },
  );
  final json = answer.json;
  if (answer.status != 200 || json is! Map<String, Object?>) {
    throw _refused(answer);
  }
  final access = json['access_token'];
  if (access is! String || access.isEmpty) {
    throw _failed('The authorization server sent no access token.');
  }
  final type = json['token_type'];
  if (type != null && (type is! String || type.toLowerCase() != 'bearer')) {
    throw _failed(
      'The authorization server issued a token type this client cannot use.',
    );
  }
  final seconds = switch (json['expires_in']) {
    final num value => value,
    final String value => num.tryParse(value),
    _ => null,
  };
  return McpTokens(
    accessToken: access,
    refreshToken: _text(json['refresh_token']) ?? refreshToken,
    expiresAt: seconds == null || seconds <= 0
        ? null
        : DateTime.now().add(
            Duration(seconds: min(seconds, 10 * 365 * 86400).round()),
          ),
    scope: _text(json['scope']),
  );
}

final class _Answer {
  const _Answer(this.status, this.headers, this.json);
  final int status;

  /// Lowercase names.
  final Map<String, String> headers;
  final Object? json;
}

/// One OAuth exchange: no redirects, 15 seconds, 1 MB. Failures never quote
/// the request or the response.
Future<_Answer> _fetch(
  http.Client client,
  String method,
  Uri url, {
  required String who,
  Map<String, String> headers = const {},
  Map<String, String>? form,
  Object? json,
  bool readBody = true,
}) async {
  final abort = Completer<void>();
  final timer = Timer(_timeout, abort.complete);
  final request = http.AbortableRequest(method, url, abortTrigger: abort.future)
    ..followRedirects = false;
  request.headers
    ..['Accept'] = 'application/json'
    ..addAll(headers);
  if (form != null) request.bodyFields = form;
  if (json != null) {
    request.headers['Content-Type'] = 'application/json';
    request.bodyBytes = utf8.encode(jsonEncode(json));
  }
  try {
    final response = await Future.any([
      client.send(request),
      abort.future.then<http.StreamedResponse>(
        (_) => throw TimeoutException(null),
      ),
    ]);
    Object? body;
    if (readBody) {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(_timeout)) {
        bytes.add(chunk);
        if (bytes.length > _maxBytes) throw _failed('$who sent too much data.');
      }
      try {
        body = jsonDecode(utf8.decode(bytes.takeBytes(), allowMalformed: true));
      } on FormatException {
        body = null;
      }
    } else {
      unawaited(response.stream.listen(null).cancel());
    }
    return _Answer(response.statusCode, {
      for (final MapEntry(:key, :value) in response.headers.entries)
        key.toLowerCase(): value,
    }, body);
  } on TimeoutException {
    throw _failed('$who did not answer in time.');
  } on http.ClientException {
    throw _failed(
      abort.isCompleted
          ? '$who did not answer in time.'
          : '$who could not be reached.',
    );
  } on IOException {
    throw _failed('$who could not be reached.');
  } finally {
    timer.cancel();
  }
}

/// The well-known protected resource metadata URIs for [mcpUrl], path-specific
/// first (RFC 9728 section 3.1).
List<Uri> _resourceMetadataUrls(Uri mcpUrl) {
  final path = _trimSlash(mcpUrl.path);
  return [
    if (path.isNotEmpty)
      _at(
        mcpUrl,
        '/.well-known/oauth-protected-resource$path',
        mcpUrl.hasQuery ? mcpUrl.query : null,
      ),
    _at(mcpUrl, '/.well-known/oauth-protected-resource'),
  ];
}

List<Uri> _authServerMetadataUrls(Uri issuer) {
  final path = _trimSlash(issuer.path);
  if (path.isEmpty) {
    return [
      _at(issuer, '/.well-known/oauth-authorization-server'),
      _at(issuer, '/.well-known/openid-configuration'),
    ];
  }
  return [
    _at(issuer, '/.well-known/oauth-authorization-server$path'),
    _at(issuer, '/.well-known/openid-configuration$path'),
    _at(issuer, '$path/.well-known/openid-configuration'),
  ];
}

Uri _at(Uri base, String path, [String? query]) => Uri(
  scheme: base.scheme,
  host: base.host,
  port: base.hasPort ? base.port : null,
  path: path,
  query: query,
);

/// The resource to request tokens for. Metadata naming a resource on another
/// origin must not be used (RFC 9728 section 3.3); without a `resource` the
/// canonical MCP URL stands in.
String? _resource(Object? value, Uri mcpUrl) {
  if (value == null) return _canonical(mcpUrl);
  if (value is! String) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.hasFragment ||
      uri.scheme != mcpUrl.scheme ||
      uri.host != mcpUrl.host ||
      uri.port != mcpUrl.port) {
    return null;
  }
  return value;
}

/// Lowercase scheme and host (as [Uri] keeps them), no default port, no
/// fragment, and no lone trailing slash.
String _canonical(Uri mcpUrl) {
  var uri = mcpUrl.removeFragment();
  if (uri.path == '/') uri = uri.replace(path: '');
  return '$uri';
}

/// An absolute https URL without credentials or fragment; plain http only to
/// a loopback host, and only when the MCP server itself is local.
Uri? _endpoint(Object? value, {required bool local}) {
  if (value is! String) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    return null;
  }
  if (uri.scheme == 'https') return uri;
  return local && uri.scheme == 'http' && _loopback(uri.host) ? uri : null;
}

/// Endpoints may come from stored data, so they are checked again on use.
Uri _secure(Uri url) {
  if (url.scheme == 'https' || (url.scheme == 'http' && _loopback(url.host))) {
    return url;
  }
  throw _failed('The authorization server is not at an https address.');
}

bool _localHttp(Uri url) => url.scheme == 'http' && _loopback(url.host);

bool _loopback(String host) =>
    host == 'localhost' ||
    (InternetAddress.tryParse(host)?.isLoopback ?? false);

/// RFC 8414 wants the metadata's issuer identical to the one asked for; only
/// a trailing slash is forgiven, since it cannot point anywhere else.
bool _sameIssuer(Object? value, String issuer) =>
    value is String &&
    (value == issuer || _trimSlash(value) == _trimSlash(issuer));

String _trimSlash(String value) =>
    value.endsWith('/') ? value.substring(0, value.length - 1) : value;

McpException _refused(_Answer answer) {
  if (answer.status >= 200 && answer.status <= 299) {
    return _failed('The authorization server sent an invalid answer.');
  }
  return McpException('oauth_failed', switch (answer.json) {
    {'error': final String error} => _refusal(error),
    _ => 'The authorization server answered HTTP ${answer.status}.',
  }, status: answer.status);
}

/// Only registered-looking error codes are repeated; descriptions may echo
/// what was sent.
String _refusal(String error) =>
    RegExp(r'^[A-Za-z0-9_.\-]{1,64}$').hasMatch(error)
    ? 'The authorization server refused the request ($error).'
    : 'The authorization server refused the request.';

McpException _failed(String message) => McpException('oauth_failed', message);

String _base64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];

String? _text(Object? value) =>
    value is String && value.isNotEmpty ? value : null;
