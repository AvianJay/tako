import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako_den/src/mcp.dart';
import 'package:tako_den/src/mcp_oauth.dart';
import 'package:test/test.dart';

import 'fake_mcp.dart';

const _mcpUrl = 'https://mcp.test/mcp';
const _redirect = 'https://den.test/v1/connectors/oauth/callback';
const _pathMetadata =
    'https://mcp.test/.well-known/oauth-protected-resource/mcp';
const _rootMetadata = 'https://mcp.test/.well-known/oauth-protected-resource';
const _oauthMetadata =
    'https://auth.test/.well-known/oauth-authorization-server';

Matcher _throwsMcp(
  String code, {
  Object? message = anything,
  Object? status = anything,
}) => throwsA(
  isA<McpException>()
      .having((e) => e.code, 'code', code)
      .having((e) => e.message, 'message', message)
      .having((e) => e.status, 'status', status),
);

/// Serves [documents] (URL to JSON) for GET, answers the MCP probe with
/// [probe] and everything else with 404, recording what was asked.
final class _Site {
  _Site(this.documents, {http.Response? probe})
    : probe =
          probe ??
          http.Response(
            '',
            401,
            headers: {'www-authenticate': 'Bearer realm="mcp"'},
          );

  final Map<String, Object?> documents;
  final http.Response probe;
  final requests = <http.Request>[];

  late final client = MockClient((request) async {
    expect(request.followRedirects, false);
    requests.add(request);
    if (request.method == 'POST' && request.url.path == '/mcp') return probe;
    final document = documents['${request.url}'];
    if (request.method == 'GET' && document != null) {
      return http.Response(
        jsonEncode(document),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response('not found', 404);
  });

  List<String> get urls => [
    for (final request in requests) '${request.method} ${request.url}',
  ];
}

Map<String, Object?> _resourceMetadata([String issuer = 'https://auth.test']) =>
    {
      'resource': _mcpUrl,
      'authorization_servers': [issuer],
    };

Map<String, Object?> _authMetadata(
  String issuer, {
  Object? pkce = const ['S256'],
  String? token,
}) => {
  'issuer': issuer,
  'authorization_endpoint': '$issuer/authorize',
  'token_endpoint': token ?? '$issuer/token',
  'response_types_supported': ['code'],
  'code_challenge_methods_supported': ?pkce,
};

final _server = McpAuthServer(
  issuer: 'https://auth.test',
  authorizationEndpoint: Uri.parse('https://auth.test/authorize'),
  tokenEndpoint: Uri.parse('https://auth.test/token'),
  resource: _mcpUrl,
);

/// Discovery, registration, consent and code exchange against [server].
Future<(McpAuthServer, ({String clientId, String? clientSecret}), McpTokens)>
_signIn(FakeMcpServer server) async {
  final web = server.client();
  final auth = await discoverMcpAuth(server.url, web);
  final registration = await registerMcpClient(
    auth,
    web,
    redirectUri: _redirect,
    clientName: 'Tako Den',
  );
  final verifier = pkceVerifier();
  final back = server.authorize(
    mcpAuthorizationUrl(
      auth,
      clientId: registration.clientId,
      redirectUri: _redirect,
      state: 'state-1',
      codeChallenge: pkceChallenge(verifier),
    ),
  );
  final tokens = await exchangeMcpCode(
    auth,
    web,
    clientId: registration.clientId,
    clientSecret: registration.clientSecret,
    code: mcpAuthorizationCode(auth, back.queryParameters),
    codeVerifier: verifier,
    redirectUri: _redirect,
  );
  return (auth, registration, tokens);
}

void main() {
  group('discoverMcpAuth', () {
    test('follows the challenge of an anonymous probe', () async {
      final server = FakeMcpServer(requireToken: 'token-1');
      final auth = await discoverMcpAuth(server.url, server.client());
      expect(auth.toJson(), {
        'issuer': 'https://auth.test',
        'authorizationEndpoint': 'https://auth.test/authorize',
        'tokenEndpoint': 'https://auth.test/token',
        'registrationEndpoint': 'https://auth.test/register',
        'clientIdMetadataDocumentSupported': false,
        'scopesSupported': ['tools'],
        'tokenEndpointAuthMethods': [
          'none',
          'client_secret_basic',
          'client_secret_post',
        ],
        'authorizationResponseIssParameterSupported': true,
        'resource': _mcpUrl,
        'scope': 'tools offline_access',
      });
      expect(server.calls.map((c) => '${c.method} ${c.url}'), [
        'POST $_mcpUrl',
        'GET $_pathMetadata',
        'GET $_oauthMetadata',
      ]);
      final probe = server.calls.first;
      expect(probe.headers['mcp-method'], 'server/discover');
      expect(probe.headers['mcp-protocol-version'], '2026-07-28');
      expect(probe.headers.containsKey('authorization'), false);
      expect((probe.json as Map)['method'], 'server/discover');
      expect(server.calls.every((c) => !c.followRedirects), true);
    });

    test('uses a given challenge without probing', () async {
      final site = _Site({
        'https://meta.test/prm': {
          'resource': 'https://mcp.test',
          'authorization_servers': ['https://auth.test'],
          'scopes_supported': ['ignored'],
        },
        _oauthMetadata: _authMetadata('https://auth.test'),
      });
      final auth = await discoverMcpAuth(
        Uri.parse(_mcpUrl),
        site.client,
        wwwAuthenticate:
            'Bearer error="insufficient_scope", scope="files:read", '
            'resource_metadata="https://meta.test/prm"',
      );
      expect(site.urls, ['GET https://meta.test/prm', 'GET $_oauthMetadata']);
      expect(auth.resource, 'https://mcp.test');
      expect(auth.scope, 'files:read');
      expect(auth.registrationEndpoint, isNull);
      expect(auth.tokenEndpointAuthMethods, isEmpty);
    });

    test(
      'falls back to the path-specific, then the root well-known URI',
      () async {
        final site = _Site(
          {
            _rootMetadata: {
              'authorization_servers': ['https://auth.test'],
              'scopes_supported': ['read', 'write'],
            },
            _oauthMetadata: _authMetadata('https://auth.test'),
          },
          probe: http.Response(
            '',
            401,
            headers: {'www-authenticate': 'Basic realm="x"'},
          ),
        );
        final auth = await discoverMcpAuth(Uri.parse(_mcpUrl), site.client);
        expect(site.urls, [
          'POST $_mcpUrl',
          'GET $_pathMetadata',
          'GET $_rootMetadata',
          'GET $_oauthMetadata',
        ]);
        // Without a resource in the metadata, the canonical MCP URL is used.
        expect(auth.resource, _mcpUrl);
        expect(auth.scope, 'read write');

        final root = _Site({
          _rootMetadata: {
            'authorization_servers': ['https://auth.test'],
          },
          _oauthMetadata: _authMetadata('https://auth.test'),
        }, probe: http.Response('{}', 200));
        final open = await discoverMcpAuth(
          Uri.parse('https://MCP.test:443/'),
          root.client,
        );
        expect(root.urls.skip(1).first, 'GET $_rootMetadata');
        expect(open.resource, 'https://mcp.test');
        expect(open.scope, isNull);
      },
    );

    test('tries OpenID Connect discovery for an issuer with a path', () async {
      final site = _Site({
        _pathMetadata: _resourceMetadata('https://auth.test/tenant1'),
        'https://auth.test/tenant1/.well-known/openid-configuration':
            _authMetadata('https://auth.test/tenant1'),
      });
      final auth = await discoverMcpAuth(Uri.parse(_mcpUrl), site.client);
      expect(site.urls.skip(2), [
        'GET https://auth.test/.well-known/oauth-authorization-server/tenant1',
        'GET https://auth.test/.well-known/openid-configuration/tenant1',
        'GET https://auth.test/tenant1/.well-known/openid-configuration',
      ]);
      expect(auth.issuer, 'https://auth.test/tenant1');
      expect(auth.tokenEndpoint, Uri.parse('https://auth.test/tenant1/token'));
    });

    test(
      'tries OpenID Connect discovery for an issuer without a path',
      () async {
        final site = _Site({
          _pathMetadata: _resourceMetadata(),
          'https://auth.test/.well-known/openid-configuration': _authMetadata(
            'https://auth.test',
          ),
        });
        final auth = await discoverMcpAuth(Uri.parse(_mcpUrl), site.client);
        expect(site.urls.skip(2), [
          'GET $_oauthMetadata',
          'GET https://auth.test/.well-known/openid-configuration',
        ]);
        expect(auth.authorizationEndpoint.path, '/authorize');
      },
    );

    test('refuses authorization servers without PKCE S256', () async {
      for (final pkce in [
        null,
        ['plain'],
      ]) {
        final site = _Site({
          _pathMetadata: _resourceMetadata(),
          _oauthMetadata: _authMetadata('https://auth.test', pkce: pkce),
        });
        await expectLater(
          discoverMcpAuth(Uri.parse(_mcpUrl), site.client),
          _throwsMcp('oauth_unsupported', message: contains('S256')),
        );
      }
    });

    test('ignores metadata that names another issuer', () async {
      final site = _Site({
        _pathMetadata: _resourceMetadata(),
        _oauthMetadata: _authMetadata('https://evil.test'),
      });
      await expectLater(
        discoverMcpAuth(Uri.parse(_mcpUrl), site.client),
        _throwsMcp('oauth_unsupported'),
      );
      expect(
        site.urls.last,
        'GET https://auth.test/.well-known/openid-configuration',
      );

      // Only a trailing slash is forgiven; the metadata's spelling is kept.
      final slash = _Site({
        _pathMetadata: _resourceMetadata('https://auth.test/'),
        _oauthMetadata: _authMetadata('https://auth.test'),
      });
      final auth = await discoverMcpAuth(Uri.parse(_mcpUrl), slash.client);
      expect(auth.issuer, 'https://auth.test');
    });

    test('refuses resource metadata for another origin', () async {
      final site = _Site({
        _pathMetadata: {
          'resource': 'https://other.test/mcp',
          'authorization_servers': ['https://auth.test'],
        },
        _oauthMetadata: _authMetadata('https://auth.test'),
      });
      await expectLater(
        discoverMcpAuth(Uri.parse(_mcpUrl), site.client),
        _throwsMcp('oauth_unsupported', message: contains('no usable')),
      );
      expect(site.urls, isNot(contains('GET $_oauthMetadata')));
    });

    test('wants https endpoints unless the MCP server is local', () async {
      final site = _Site({
        _pathMetadata: _resourceMetadata(),
        _oauthMetadata: _authMetadata(
          'https://auth.test',
          token: 'http://auth.test/token',
        ),
      });
      await expectLater(
        discoverMcpAuth(Uri.parse(_mcpUrl), site.client),
        _throwsMcp('oauth_unsupported', message: contains('https')),
      );

      final local = _Site({
        'http://127.0.0.1:8080/.well-known/oauth-protected-resource/mcp': {
          'resource': 'http://127.0.0.1:8080/mcp',
          'authorization_servers': ['http://localhost:9000'],
        },
        'http://localhost:9000/.well-known/oauth-authorization-server':
            _authMetadata('http://localhost:9000'),
      });
      final auth = await discoverMcpAuth(
        Uri.parse('http://127.0.0.1:8080/mcp'),
        local.client,
      );
      expect(auth.tokenEndpoint, Uri.parse('http://localhost:9000/token'));
      expect(auth.resource, 'http://127.0.0.1:8080/mcp');
    });

    test('says when a server does not ask for authorization', () async {
      final site = _Site({}, probe: http.Response('{}', 200));
      await expectLater(
        discoverMcpAuth(Uri.parse(_mcpUrl), site.client),
        _throwsMcp(
          'oauth_unsupported',
          message: 'The MCP server does not ask for authorization.',
        ),
      );
      final asking = _Site({});
      await expectLater(
        discoverMcpAuth(Uri.parse(_mcpUrl), asking.client),
        _throwsMcp('oauth_unsupported', message: contains('asks for')),
      );
    });

    test('reports an unreachable server as oauth_failed', () async {
      final client = MockClient(
        (_) async => throw http.ClientException('refused, token=abc'),
      );
      await expectLater(
        discoverMcpAuth(Uri.parse(_mcpUrl), client),
        _throwsMcp(
          'oauth_failed',
          message: 'The MCP server could not be reached.',
        ),
      );
    });
  });

  group('registration and tokens', () {
    test('registers a public client per RFC 7591', () async {
      final server = FakeMcpServer();
      final web = server.client();
      final auth = await discoverMcpAuth(
        server.url,
        web,
        wwwAuthenticate:
            'Bearer resource_metadata="${server.resourceMetadataUrl}"',
      );
      final registration = await registerMcpClient(
        auth,
        web,
        redirectUri: _redirect,
        clientName: 'Tako Den',
        clientUri: 'https://den.test',
      );
      expect(registration.clientId, 'client-1');
      expect(registration.clientSecret, isNull);
      expect(server.registrations.single, {
        'redirect_uris': [_redirect],
        'client_name': 'Tako Den',
        'client_uri': 'https://den.test',
        'grant_types': ['authorization_code', 'refresh_token'],
        'response_types': ['code'],
        'token_endpoint_auth_method': 'none',
        'application_type': 'web',
      });
      await registerMcpClient(
        auth,
        web,
        redirectUri: 'http://127.0.0.1:8787/callback',
        clientName: 'Tako Den',
      );
      expect(server.registrations.last['application_type'], 'native');
      expect(server.registrations.last.containsKey('client_uri'), false);

      final confidential = FakeMcpServer(registrationSecret: 's3cret');
      final secretAuth = await discoverMcpAuth(
        confidential.url,
        confidential.client(),
      );
      final withSecret = await registerMcpClient(
        secretAuth,
        confidential.client(),
        redirectUri: _redirect,
        clientName: 'Tako Den',
      );
      expect(withSecret.clientSecret, 's3cret');
    });

    test('registration failures say why without echoing details', () async {
      await expectLater(
        registerMcpClient(
          _server,
          MockClient((_) async => http.Response('', 500)),
          redirectUri: _redirect,
          clientName: 'Tako Den',
        ),
        _throwsMcp('oauth_unsupported'),
      );
      final server = McpAuthServer(
        issuer: 'https://auth.test',
        authorizationEndpoint: Uri.parse('https://auth.test/authorize'),
        tokenEndpoint: Uri.parse('https://auth.test/token'),
        registrationEndpoint: Uri.parse('https://auth.test/register'),
        resource: _mcpUrl,
      );
      final refusing = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': 'invalid_redirect_uri',
            'error_description': 'Not allowed: $_redirect',
          }),
          400,
        ),
      );
      await expectLater(
        registerMcpClient(
          server,
          refusing,
          redirectUri: _redirect,
          clientName: 'Tako Den',
        ),
        _throwsMcp(
          'oauth_failed',
          status: 400,
          message:
              'The authorization server refused the request '
              '(invalid_redirect_uri).',
        ),
      );
    });

    test('builds the authorization URL with PKCE and the resource', () {
      final server = McpAuthServer(
        issuer: 'https://auth.test',
        authorizationEndpoint: Uri.parse(
          'https://auth.test/authorize?prompt=consent',
        ),
        tokenEndpoint: Uri.parse('https://auth.test/token'),
        resource: _mcpUrl,
        scope: 'tools offline_access',
      );
      Uri url(McpAuthServer server, {String? scope}) => mcpAuthorizationUrl(
        server,
        clientId: 'client-1',
        redirectUri: _redirect,
        state: 'state-1',
        codeChallenge: 'challenge',
        scope: scope,
      );
      expect(url(server).queryParameters, {
        'prompt': 'consent',
        'response_type': 'code',
        'client_id': 'client-1',
        'redirect_uri': _redirect,
        'state': 'state-1',
        'code_challenge': 'challenge',
        'code_challenge_method': 'S256',
        'resource': _mcpUrl,
        'scope': 'tools offline_access',
      });
      expect(url(server).path, '/authorize');
      expect(
        url(server, scope: 'files:read').queryParameters['scope'],
        'files:read',
      );
      expect(url(_server).queryParameters.containsKey('scope'), false);
    });

    test(
      'signs in end to end and refreshes, keeping the refresh token',
      () async {
        final server = FakeMcpServer(requireToken: 'token-1');
        final web = server.client();
        McpException? denied;
        try {
          await McpClient(server.url, client: web).connect();
        } on McpException catch (e) {
          denied = e;
        }
        expect(denied?.code, 'unauthorized');

        final auth = await discoverMcpAuth(
          server.url,
          web,
          wwwAuthenticate: denied?.wwwAuthenticate,
        );
        final registration = await registerMcpClient(
          auth,
          web,
          redirectUri: _redirect,
          clientName: 'Tako Den',
        );
        final verifier = pkceVerifier();
        final back = server.authorize(
          mcpAuthorizationUrl(
            auth,
            clientId: registration.clientId,
            redirectUri: _redirect,
            state: 'state-1',
            codeChallenge: pkceChallenge(verifier),
          ),
        );
        expect(back.queryParameters['state'], 'state-1');
        final code = mcpAuthorizationCode(auth, back.queryParameters);
        final tokens = await exchangeMcpCode(
          auth,
          web,
          clientId: registration.clientId,
          code: code,
          codeVerifier: verifier,
          redirectUri: _redirect,
        );
        expect(tokens.accessToken, 'token-1');
        expect(tokens.tokenType, 'Bearer');
        expect(tokens.scope, 'tools offline_access');
        expect(
          tokens.expiresAt!.difference(DateTime.now()).inSeconds,
          inInclusiveRange(3590, 3600),
        );
        expect(tokens.expiringSoon, false);
        final exchange = server.calls.last;
        expect(exchange.form, {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': _redirect,
          'code_verifier': verifier,
          'resource': _mcpUrl,
          'client_id': 'client-1',
        });
        expect(exchange.headers.containsKey('authorization'), false);

        final client = McpClient(
          server.url,
          client: web,
          headers: () async => {
            'Authorization': 'Bearer ${tokens.accessToken}',
          },
        );
        expect(await client.listTools(), hasLength(3));

        final refreshed = await refreshMcpTokens(
          auth,
          web,
          clientId: registration.clientId,
          refreshToken: tokens.refreshToken!,
        );
        expect(refreshed.accessToken, 'token-1');
        expect(refreshed.refreshToken, tokens.refreshToken);
        expect(server.calls.last.form, {
          'grant_type': 'refresh_token',
          'refresh_token': tokens.refreshToken,
          'resource': _mcpUrl,
          'client_id': 'client-1',
        });
      },
    );

    test('a rotated refresh token replaces the old one', () async {
      final server = FakeMcpServer(rotateRefreshTokens: true);
      final (auth, registration, tokens) = await _signIn(server);
      final refreshed = await refreshMcpTokens(
        auth,
        server.client(),
        clientId: registration.clientId,
        refreshToken: tokens.refreshToken!,
      );
      expect(
        refreshed.refreshToken,
        allOf(isNotNull, isNot(tokens.refreshToken)),
      );
      await expectLater(
        refreshMcpTokens(
          auth,
          server.client(),
          clientId: registration.clientId,
          refreshToken: tokens.refreshToken!,
        ),
        _throwsMcp(
          'oauth_failed',
          status: 400,
          message:
              'The authorization server refused the request (invalid_grant).',
        ),
      );
    });

    test(
      'a client secret goes in Basic auth when the server offers it',
      () async {
        final server = FakeMcpServer(registrationSecret: 'se:cr/et+');
        final (_, registration, tokens) = await _signIn(server);
        expect(registration.clientSecret, 'se:cr/et+');
        expect(tokens.accessToken, 'fake-access-token');
        final exchange = server.calls.last;
        final pair = 'client-1:${Uri.encodeQueryComponent('se:cr/et+')}';
        expect(
          exchange.headers['authorization'],
          'Basic ${base64.encode(utf8.encode(pair))}',
        );
        expect(exchange.form.containsKey('client_id'), false);
        expect(exchange.form.containsKey('client_secret'), false);

        // No advertised methods means client_secret_basic (RFC 8414).
        http.Request? sent;
        await refreshMcpTokens(
          _server,
          MockClient((request) async {
            sent = request;
            return http.Response('{"access_token":"a"}', 200);
          }),
          clientId: 'id',
          clientSecret: 'secret',
          refreshToken: 'r',
        );
        expect(sent?.headers['authorization'], startsWith('Basic '));
      },
    );

    test('and in the form when only client_secret_post is offered', () async {
      final server = FakeMcpServer(
        registrationSecret: 'secret',
        tokenAuthMethods: ['client_secret_post'],
      );
      final (_, _, tokens) = await _signIn(server);
      expect(tokens.accessToken, 'fake-access-token');
      final exchange = server.calls.last;
      expect(exchange.headers.containsKey('authorization'), false);
      expect(exchange.form['client_id'], 'client-1');
      expect(exchange.form['client_secret'], 'secret');
    });

    test(
      'token errors name the OAuth error but nothing that was sent',
      () async {
        final server = FakeMcpServer();
        final (auth, registration, _) = await _signIn(server);
        await expectLater(
          exchangeMcpCode(
            auth,
            server.client(),
            clientId: registration.clientId,
            code: 'code-unknown',
            codeVerifier: 'verifier-secret',
            redirectUri: _redirect,
          ),
          throwsA(
            isA<McpException>()
                .having((e) => e.code, 'code', 'oauth_failed')
                .having((e) => e.status, 'status', 400)
                .having((e) => e.message, 'message', contains('invalid_grant'))
                .having(
                  (e) => e.message,
                  'message',
                  isNot(anyOf(contains('code-unknown'), contains('verifier'))),
                ),
          ),
        );
      },
    );

    test('token responses need a usable bearer token', () async {
      for (final (body, message) in [
        (
          {'token_type': 'Bearer'},
          'The authorization server sent no access token.',
        ),
        ({'access_token': 'a', 'token_type': 'DPoP'}, contains('token type')),
      ]) {
        await expectLater(
          refreshMcpTokens(
            _server,
            MockClient((_) async => http.Response(jsonEncode(body), 200)),
            clientId: 'id',
            refreshToken: 'r',
          ),
          _throwsMcp('oauth_failed', message: message),
        );
      }
      final soon = await refreshMcpTokens(
        _server,
        MockClient(
          (_) async => http.Response(
            '{"access_token":"a","token_type":"bearer","expires_in":"30"}',
            200,
          ),
        ),
        clientId: 'id',
        refreshToken: 'r',
      );
      expect(soon.expiringSoon, true);
      expect(soon.refreshToken, 'r');

      final plain = McpAuthServer(
        issuer: 'https://auth.test',
        authorizationEndpoint: Uri.parse('https://auth.test/authorize'),
        tokenEndpoint: Uri.parse('http://auth.test/token'),
        resource: _mcpUrl,
      );
      await expectLater(
        refreshMcpTokens(
          plain,
          MockClient((_) async => fail('must not send')),
          clientId: 'id',
          refreshToken: 'r',
        ),
        _throwsMcp('oauth_failed', message: contains('https')),
      );
    });

    test('authorization responses are checked as RFC 9207 requires', () {
      final strict = McpAuthServer(
        issuer: 'https://auth.test',
        authorizationEndpoint: Uri.parse('https://auth.test/authorize'),
        tokenEndpoint: Uri.parse('https://auth.test/token'),
        resource: _mcpUrl,
        authorizationResponseIssParameterSupported: true,
      );
      expect(
        mcpAuthorizationCode(strict, {'code': 'c', 'iss': 'https://auth.test'}),
        'c',
      );
      for (final query in [
        {'code': 'c'},
        {'code': 'c', 'iss': 'https://Auth.test'},
        {'code': 'c', 'iss': 'https://auth.test/'},
      ]) {
        expect(
          () => mcpAuthorizationCode(strict, query),
          _throwsMcp('oauth_failed', message: contains('expected')),
        );
      }
      expect(mcpAuthorizationCode(_server, {'code': 'c'}), 'c');
      expect(
        () => mcpAuthorizationCode(_server, {
          'code': 'c',
          'iss': 'https://evil.test',
        }),
        _throwsMcp('oauth_failed'),
      );
      expect(
        () => mcpAuthorizationCode(_server, {
          'error': 'access_denied',
          'error_description': 'secret details',
        }),
        _throwsMcp(
          'oauth_failed',
          message:
              'The authorization server refused the request '
              '(access_denied).',
        ),
      );
      expect(
        () => mcpAuthorizationCode(_server, {}),
        _throwsMcp('oauth_failed', message: contains('no code')),
      );
    });
  });

  test('parseBearerChallenge reads the first Bearer challenge', () {
    final cases = <String, Map<String, String>>{
      'Bearer resource_metadata="https://mcp.test/prm", '
          'scope="files:read files:write"': {
        'resource_metadata': 'https://mcp.test/prm',
        'scope': 'files:read files:write',
      },
      'Basic realm="basic", Bearer realm="mcp", error="invalid_token"': {
        'realm': 'mcp',
        'error': 'invalid_token',
      },
      r'bearer   error = "insufficient_scope" , error_description="The \"files\" scope"':
          {
            'error': 'insufficient_scope',
            'error_description': 'The "files" scope',
          },
      'Negotiate a1b2/c3+d4==, BEARER Realm=example,Scope="x"': {
        'realm': 'example',
        'scope': 'x',
      },
      'DPoP algs="ES256",Bearer scope="first",Bearer scope="second"': {
        'scope': 'first',
      },
      'Bearer realm="unterminated': {'realm': 'unterminated'},
      'Basic realm="only basic"': {},
      'Bearer': {},
      '': {},
    };
    for (final MapEntry(key: header, value: expected) in cases.entries) {
      expect(parseBearerChallenge(header), expected, reason: header);
    }
  });

  test('PKCE matches RFC 7636 and makes fresh verifiers', () {
    expect(
      pkceChallenge('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'),
      'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
    );
    final verifier = pkceVerifier();
    expect(verifier, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
    expect(pkceVerifier(), isNot(verifier));
  });

  test('authorization data and tokens survive JSON', () {
    final auth = McpAuthServer(
      issuer: 'https://Auth.test:443/',
      authorizationEndpoint: Uri.parse('https://auth.test/authorize'),
      tokenEndpoint: Uri.parse('https://auth.test/token'),
      registrationEndpoint: Uri.parse('https://auth.test/register'),
      clientIdMetadataDocumentSupported: true,
      scopesSupported: ['tools'],
      tokenEndpointAuthMethods: ['none'],
      authorizationResponseIssParameterSupported: true,
      resource: _mcpUrl,
      scope: 'tools',
    );
    final copy = McpAuthServer.fromJson(
      jsonDecode(jsonEncode(auth.toJson())) as Map<String, Object?>,
    );
    expect(copy.toJson(), auth.toJson());
    expect(copy.issuer, 'https://Auth.test:443/');
    expect(() => McpAuthServer.fromJson({}), throwsFormatException);

    final tokens = McpTokens(
      accessToken: 'a',
      refreshToken: 'r',
      expiresAt: DateTime.utc(2030),
      scope: 'tools',
    );
    expect(tokens.toJson(), {
      'accessToken': 'a',
      'refreshToken': 'r',
      'expiresAt': '2030-01-01T00:00:00.000Z',
      'scope': 'tools',
      'tokenType': 'Bearer',
    });
    final restored = McpTokens.fromJson(
      jsonDecode(jsonEncode(tokens.toJson())) as Map<String, Object?>,
    );
    expect(restored.toJson(), tokens.toJson());
    expect(restored.expiringSoon, false);
    expect(
      McpTokens(
        accessToken: 'a',
        expiresAt: DateTime.now().add(const Duration(seconds: 30)),
      ).expiringSoon,
      true,
    );
    expect(const McpTokens(accessToken: 'a').expiringSoon, false);
    expect(
      McpTokens.fromJson({'accessToken': 'a', 'expiresAt': 0}).expiresAt,
      DateTime.utc(1970),
    );
    expect(() => McpTokens.fromJson({}), throwsFormatException);
  });
}
