import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako_den/src/mcp.dart';
import 'package:test/test.dart';

import 'fake_mcp.dart';

const _wait = Duration(seconds: 5);

Matcher _throwsMcp(
  String code, {
  Object? status = anything,
  Object? message = anything,
}) => throwsA(
  isA<McpException>()
      .having((e) => e.code, 'code', code)
      .having((e) => e.status, 'status', status)
      .having((e) => e.message, 'message', message),
);

List<Object?> _methods(FakeMcpServer server) => [
  for (final message in server.received) message['method'],
];

List<FakeCall> _posts(FakeMcpServer server) => [
  for (final call in server.calls)
    if (call.method == 'POST') call,
];

Map<String, Object?> _params(Map<String, Object?> message) =>
    message['params'] as Map<String, Object?>;

http.StreamedResponse _jsonResponse(Object? body, {int status = 200}) =>
    http.StreamedResponse(
      http.ByteStream.fromBytes(utf8.encode(jsonEncode(body))),
      status,
      headers: {'content-type': 'application/json'},
    );

FakeToolHandler _textTool(String Function(String name, Map args) text) =>
    (name, arguments) => {
      'content': [
        {'type': 'text', 'text': text(name, arguments)},
      ],
    };

/// A tool call that never finishes, and a future that says it started.
(FakeToolHandler, Future<void>) _hangingTool() {
  final started = Completer<void>();
  return (
    (_, _) {
      started.complete();
      return Completer<Map<String, Object?>>().future;
    },
    started.future,
  );
}

const _queryTool = <String, Object?>{
  'name': 'query',
  'inputSchema': {
    'type': 'object',
    'properties': {
      'region': {'type': 'string', 'x-mcp-header': 'Region'},
      'limit': {'type': 'integer', 'x-mcp-header': 'Limit'},
      'sql': {'type': 'string'},
    },
  },
};

void main() {
  group('McpCallResult.text', () {
    test('joins text and describes every other kind of content', () {
      final result = McpCallResult.fromJson({
        'content': [
          {'type': 'text', 'text': 'first'},
          {'type': 'image', 'data': 'AAAA', 'mimeType': 'image/png'},
          {'type': 'audio', 'data': 'AAAA', 'mimeType': 'audio/wav'},
          {
            'type': 'resource_link',
            'uri': 'file:///src/main.rs',
            'name': 'main.rs',
          },
          {
            'type': 'resource',
            'resource': {'uri': 'file:///notes.txt', 'text': 'Notes.'},
          },
          {
            'type': 'resource',
            'resource': {'uri': 'file:///photo.jpg', 'blob': 'AAAA'},
          },
          {'type': 'text', 'text': 'last'},
          'not an item',
        ],
        'structuredContent': {'ignored': true},
      });
      expect(result.content, hasLength(7));
      expect(
        result.text,
        'first\n\n'
        '[image: image/png]\n\n'
        '[audio: audio/wav]\n\n'
        '[link: main.rs <file:///src/main.rs>]\n\n'
        'file:///notes.txt\nNotes.\n\n'
        '[file: file:///photo.jpg]\n\n'
        'last',
      );
    });

    test('uses structured content as JSON when there is no text item', () {
      final result = McpCallResult.fromJson({
        'content': [
          {'type': 'image', 'data': 'AAAA'},
          {'type': 'resource_link', 'uri': 'https://x.test/a'},
        ],
        'structuredContent': {'temperature': 21.5},
      });
      expect(
        result.text,
        '[image]\n\n[link: <https://x.test/a>]\n\n{"temperature":21.5}',
      );
    });

    test('says (no output) when empty and serializes with its text', () {
      final empty = McpCallResult.fromJson({'content': <Object?>[]});
      expect(empty.text, '(no output)');
      final failed = McpCallResult.fromJson({
        'content': [
          {'type': 'text', 'text': 'Nope.'},
        ],
        'isError': true,
      });
      expect(failed.toJson(), {
        'content': [
          {'type': 'text', 'text': 'Nope.'},
        ],
        'isError': true,
        'text': 'Nope.',
      });
      expect(
        const McpCallResult(structuredContent: 1).toJson(),
        containsPair('structuredContent', 1),
      );
    });
  });

  test('McpTool.fromJson fills a missing or non-object schema', () {
    final tool = McpTool.fromJson({
      'name': 'lookup',
      'title': 'Lookup',
      'inputSchema': 'nope',
      'annotations': {'readOnlyHint': true},
    });
    expect(tool.readOnly, true);
    expect(tool.toJson(), {
      'name': 'lookup',
      'title': 'Lookup',
      'description': '',
      'inputSchema': {'type': 'object', 'properties': <String, Object?>{}},
      'annotations': {'readOnlyHint': true},
    });
    expect(McpTool.fromJson({'name': 'bare'}).readOnly, false);
    expect(() => McpTool.fromJson({'title': 'x'}), throwsFormatException);
  });

  group('modern servers', () {
    test(
      'discover, paginated tools/list and tools/call carry the protocol',
      () async {
        final server = FakeMcpServer(pageSize: 2);
        final client = McpClient(server.url, client: server.client());
        final info = await client.connect();
        expect(info.toJson(), {
          'protocolVersion': '2026-07-28',
          'modern': true,
          'name': 'Fake MCP',
          'version': '1.0.0',
          'instructions': 'Use echo to repeat text.',
        });
        final tools = await client.listTools();
        expect(tools.map((t) => t.name), ['echo', 'add', 'boom']);
        expect(tools.map((t) => t.readOnly), [true, false, false]);
        expect(tools.first.title, 'Echo');
        final result = await client.callTool('echo', {'text': 'hi'});
        expect(result.text, 'hi');
        expect(result.isError, false);
        expect((await client.callTool('add', {'a': 2, 'b': 3})).text, '5');

        expect(_methods(server), [
          'server/discover',
          'tools/list',
          'tools/list',
          'tools/call',
          'tools/call',
        ]);
        expect(server.received.map((m) => m['id']), [1, 2, 3, 4, 5]);
        expect(_params(server.received[1]).containsKey('cursor'), false);
        expect(_params(server.received[2])['cursor'], 'page-2');
        for (final (index, call) in _posts(server).indexed) {
          final message = server.received[index];
          expect(call.headers['mcp-method'], message['method']);
          expect(call.headers['mcp-protocol-version'], '2026-07-28');
          expect(call.headers['accept'], 'application/json, text/event-stream');
          expect(call.headers['content-type'], 'application/json');
          expect(call.headers.containsKey('mcp-session-id'), false);
          expect(call.followRedirects, false);
          expect(_params(message)['_meta'], {
            'io.modelcontextprotocol/protocolVersion': '2026-07-28',
            'io.modelcontextprotocol/clientInfo': {
              'name': 'Tako Den',
              'version': '0.3.0',
            },
            'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
          });
        }
        expect(_posts(server)[3].headers['mcp-name'], 'echo');
        expect(_posts(server)[1].headers.containsKey('mcp-name'), false);
        expect(
          server.calls.every((c) => c.headers['authorization'] == null),
          true,
        );
      },
    );

    test('reads SSE answers with notifications and split UTF-8', () async {
      final server = FakeMcpServer(sse: true);
      final client = McpClient(server.url, client: server.client());
      expect((await client.connect()).modern, true);
      expect(await client.listTools(), hasLength(3));
      final result = await client.callTool('echo', {'text': 'héllo 世界 ✓'});
      expect(result.text, 'héllo 世界 ✓');
    });

    test('parses SSE fields split across chunks and CR/LF pairs', () async {
      Future<McpServerInfo> discover(List<String> chunks) => McpClient(
        Uri.parse('https://sse.test/mcp'),
        client: MockClient.streaming(
          (request, body) async => http.StreamedResponse(
            Stream.fromIterable(chunks.map(utf8.encode)),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          ),
        ),
      ).connect();

      final info = await discover([
        ': keep-alive\r\nevent: other\r\ndata: {"jsonrpc":"2.0","id":1,"result":',
        '{"supportedVersions":["2099-01-01"]}}\r\n\r\n',
        'event: message\r\ndata: {"jsonrpc":"2.0","id":1,\r',
        '\ndata:"result":{"supportedVersions":["2026-07-28"],\r',
        '\ndata: "_meta":{"io.modelcontextprotocol/serverInfo":',
        '{"name":"Split"}}}}\r',
        '\n\r',
        '\n',
      ]);
      expect(info.name, 'Split');
      // A last event without its blank line still counts.
      final unterminated = await discover([
        'data: {"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}',
      ]);
      expect(unterminated.modern, true);
    });

    test('accepts a numeric id echoed back as a string', () async {
      final client = McpClient(
        Uri.parse('https://loose.test/mcp'),
        client: MockClient.streaming(
          (request, body) async => _jsonResponse({
            'jsonrpc': '2.0',
            'id': '1',
            'result': {'supportedVersions': <String>[], 'capabilities': {}},
          }),
        ),
      );
      expect((await client.connect()).protocolVersion, '2026-07-28');
    });

    test('encodes unsafe names and x-mcp-header arguments as Base64', () async {
      final server = FakeMcpServer(
        tools: [
          {
            'name': 'héllo',
            'inputSchema': {'type': 'object'},
          },
          _queryTool,
        ],
        callHandler: _textTool((name, args) => '$name ${jsonEncode(args)}'),
      );
      final client = McpClient(server.url, client: server.client());
      await client.listTools();

      await client.callTool('héllo', {});
      expect(
        server.calls.last.headers['mcp-name'],
        '=?base64?${base64.encode(utf8.encode('héllo'))}?=',
      );

      await client.callTool('query', {
        'region': 'us-west1',
        'limit': 5,
        'sql': 'SELECT 1',
      });
      expect(server.calls.last.headers['mcp-param-region'], 'us-west1');
      expect(server.calls.last.headers['mcp-param-limit'], '5');

      for (final region in [' padded ', '世界', 'line\nbreak', '=?base64?x?=']) {
        await client.callTool('query', {'region': region});
        expect(
          server.calls.last.headers['mcp-param-region'],
          '=?base64?${base64.encode(utf8.encode(region))}?=',
        );
        expect(server.calls.last.headers.containsKey('mcp-param-limit'), false);
      }
    });

    test(
      'leaves out tools whose x-mcp-header annotations are invalid',
      () async {
        Map<String, Object?> tool(String name, Map<String, Object?> props) => {
          'name': name,
          'inputSchema': {'type': 'object', 'properties': props},
        };
        final server = FakeMcpServer(
          tools: [
            _queryTool,
            tool('in_array', {
              'rows': {
                'type': 'array',
                'items': {'type': 'string', 'x-mcp-header': 'Row'},
              },
            }),
            tool('twice', {
              'a': {'type': 'string', 'x-mcp-header': 'Same'},
              'b': {'type': 'string', 'x-mcp-header': 'same'},
            }),
            tool('number', {
              'n': {'type': 'number', 'x-mcp-header': 'N'},
            }),
            tool('bad_name', {
              'n': {'type': 'string', 'x-mcp-header': 'Has Space'},
            }),
            tool('nested_ok', {
              'filter': {
                'type': 'object',
                'properties': {
                  'tenant': {
                    'type': ['string', 'null'],
                    'x-mcp-header': 'Tenant',
                  },
                },
              },
              'note': {
                'type': 'string',
                'default': {'x-mcp-header': 'not a schema'},
              },
            }),
          ],
          callHandler: _textTool((name, args) => 'ok'),
        );
        final client = McpClient(server.url, client: server.client());
        final tools = await client.listTools();
        expect(tools.map((t) => t.name), ['query', 'nested_ok']);
        await client.callTool('nested_ok', {
          'filter': {'tenant': 'acme'},
        });
        expect(server.calls.last.headers['mcp-param-tenant'], 'acme');
      },
    );

    test(
      'a HeaderMismatch for an unseen tool refreshes the list once',
      () async {
        final server = FakeMcpServer(
          tools: [_queryTool],
          callHandler: _textTool((name, args) => 'rows'),
        );
        final client = McpClient(server.url, client: server.client());
        expect((await client.callTool('query', {'region': 'eu'})).text, 'rows');
        expect(_methods(server), [
          'server/discover',
          'tools/call',
          'tools/list',
          'tools/call',
        ]);
        expect(server.calls.last.headers['mcp-param-region'], 'eu');
      },
    );

    test(
      'merges caller headers before every request; protocol headers win',
      () async {
        final server = FakeMcpServer();
        var asked = 0;
        final client = McpClient(
          server.url,
          client: server.client(),
          headers: () async {
            asked++;
            return {
              'X-Connector': 'yes',
              'Authorization': 'Bearer token-$asked',
              'mcp-method': 'bogus',
              'MCP-Protocol-Version': 'bogus',
              'Mcp-Session-Id': 'stolen',
              'Content-Type': 'text/plain',
            };
          },
        );
        await client.listTools();
        await client.callTool('echo', {'text': 'x'});
        expect(asked, server.calls.length);
        expect(server.calls.map((c) => c.headers['authorization']), [
          'Bearer token-1',
          'Bearer token-2',
          'Bearer token-3',
        ]);
        for (final call in server.calls) {
          expect(call.headers['x-connector'], 'yes');
          expect(call.headers['mcp-protocol-version'], '2026-07-28');
          expect(call.headers['content-type'], 'application/json');
          expect(call.headers.containsKey('mcp-session-id'), false);
        }
        expect(server.calls.map((c) => c.headers['mcp-method']), [
          'server/discover',
          'tools/list',
          'tools/call',
        ]);
      },
    );

    test('concurrent callers share one connection attempt', () async {
      final server = FakeMcpServer();
      final client = McpClient(server.url, client: server.client());
      await Future.wait([
        client.connect(),
        client.connect(),
        client.listTools(),
        client.callTool('echo', {'text': 'x'}),
      ]);
      expect(
        _methods(server).where((m) => m == 'server/discover'),
        hasLength(1),
      );
    });
  });

  group('era detection', () {
    test('falls back to initialize after a 400 that is not modern', () async {
      final server = FakeMcpServer(modern: false);
      final client = McpClient(server.url, client: server.client());
      final info = await client.connect();
      expect(info.toJson(), {
        'protocolVersion': '2025-11-25',
        'modern': false,
        'name': 'Fake legacy MCP',
        'version': '0.9.0',
        'instructions': 'Use echo to repeat text.',
      });
      expect(await client.listTools(), hasLength(3));
      expect(_methods(server), [
        'server/discover',
        'initialize',
        'notifications/initialized',
        'tools/list',
      ]);
      expect(_params(server.received[1]), {
        'protocolVersion': '2025-11-25',
        'capabilities': <String, Object?>{},
        'clientInfo': {'name': 'Tako Den', 'version': '0.3.0'},
      });
    });

    test('a sessionless server answering -32601 is legacy as well', () async {
      final server = FakeMcpServer(modern: false, legacySessions: false);
      final client = McpClient(server.url, client: server.client());
      expect((await client.connect()).modern, false);
      expect((await client.callTool('echo', {'text': 'ok'})).text, 'ok');
      expect(
        server.calls.every((c) => c.headers['mcp-session-id'] == null),
        true,
      );
    });

    test('does not fall back on UnsupportedProtocolVersionError', () async {
      final server = FakeMcpServer(supportedVersions: ['2027-01-01']);
      final client = McpClient(server.url, client: server.client());
      await expectLater(
        client.connect(),
        _throwsMcp('unsupported_version', message: contains('2027-01-01')),
      );
      expect(_methods(server), ['server/discover']);
    });

    test('retries -32022 once with a version it knows from the list', () async {
      final server = FakeMcpServer();
      var rejected = false;
      final client = McpClient(
        server.url,
        client: MockClient.streaming((request, body) async {
          if (rejected) return server.handle(request, body);
          rejected = true;
          return _jsonResponse({
            'jsonrpc': '2.0',
            'id': 1,
            'error': {
              'code': -32022,
              'message': 'Unsupported protocol version',
              'data': {
                'supported': ['2025-11-25', '2026-07-28'],
                'requested': '2026-07-28',
              },
            },
          }, status: 400);
        }),
      );
      expect((await client.connect()).modern, true);
      expect(_methods(server), ['server/discover']);
      expect(server.received.single['id'], 2);
    });

    test(
      're-detects once when a known server stops accepting the version',
      () async {
        final server = FakeMcpServer();
        final client = McpClient(server.url, client: server.client());
        await client.listTools();
        server.supportedVersions = ['2027-01-01'];
        await expectLater(
          client.callTool('echo', {'text': 'x'}),
          _throwsMcp('unsupported_version'),
        );
        expect(_methods(server), [
          'server/discover',
          'tools/list',
          'tools/call',
          'server/discover',
        ]);
      },
    );

    test('accepts older legacy versions it knows and nothing else', () async {
      final older = FakeMcpServer(modern: false, legacyVersion: '2025-06-18');
      final client = McpClient(older.url, client: older.client());
      expect((await client.connect()).protocolVersion, '2025-06-18');
      await client.listTools();
      expect(older.calls.last.headers['mcp-protocol-version'], '2025-06-18');

      final ancient = FakeMcpServer(modern: false, legacyVersion: '2024-11-05');
      await expectLater(
        McpClient(ancient.url, client: ancient.client()).connect(),
        _throwsMcp('unsupported_version', message: contains('2024-11-05')),
      );
    });
  });

  group('legacy sessions', () {
    test(
      'keeps the session and answers ping and other requests on SSE streams',
      () async {
        final server = FakeMcpServer(modern: false, sse: true);
        final client = McpClient(server.url, client: server.client());
        expect((await client.connect()).modern, false);
        expect(await client.listTools(), hasLength(3));
        final result = await client.callTool('echo', {'text': 'héllo wörld'});
        expect(result.text, 'héllo wörld');

        final pong = await server
            .waitFor((m) => m['id'] == 'ping-1' && m['method'] == null)
            .timeout(_wait);
        expect(pong, {'jsonrpc': '2.0', 'id': 'ping-1', 'result': {}});
        final roots = await server
            .waitFor((m) => m['id'] == 'roots-1' && m['method'] == null)
            .timeout(_wait);
        expect((roots['error'] as Map)['code'], -32601);

        expect(server.sessions, 1);
        final posts = _posts(server);
        expect(posts[0].headers['mcp-method'], 'server/discover');
        expect(posts[1].headers.containsKey('mcp-session-id'), false);
        expect(posts[1].headers.containsKey('mcp-protocol-version'), false);
        for (final call in posts.skip(2)) {
          expect(call.headers['mcp-session-id'], 'session-1');
          expect(call.headers['mcp-protocol-version'], '2025-11-25');
          expect(call.headers.containsKey('mcp-method'), false);
        }
        final call = server.received.firstWhere(
          (m) => m['method'] == 'tools/call',
        );
        expect(_params(call).containsKey('_meta'), false);
      },
    );

    test('re-initializes once when the session expires', () async {
      final server = FakeMcpServer(modern: false, expireSessionsAfter: 1);
      final client = McpClient(server.url, client: server.client());
      await client.listTools();
      expect((await client.callTool('add', {'a': 2, 'b': 3})).text, '5');
      expect(server.sessions, 2);
      expect(_methods(server), [
        'server/discover',
        'initialize',
        'notifications/initialized',
        'tools/list',
        'tools/call',
        'initialize',
        'notifications/initialized',
        'tools/call',
      ]);
      expect(server.calls.last.headers['mcp-session-id'], 'session-2');
    });

    test('gives up when the new session expires as well', () async {
      final server = FakeMcpServer(modern: false, expireSessionsAfter: 0);
      final client = McpClient(server.url, client: server.client());
      await expectLater(
        client.listTools(),
        _throwsMcp('rpc_error', status: 404, message: 'Session not found'),
      );
      expect(server.sessions, 2);
    });

    test('close ends the session with DELETE and ignores failures', () async {
      final server = FakeMcpServer(modern: false);
      final client = McpClient(server.url, client: server.client());
      await client.connect();
      await client.close();
      expect(server.deleted, ['session-1']);
      expect(server.calls.last.method, 'DELETE');
      expect(server.calls.last.headers['mcp-protocol-version'], '2025-11-25');

      await client.listTools();
      expect(server.sessions, 2);
      server.failWith = http.Response('nope', 500);
      await client.close();
      expect(server.calls.last.method, 'DELETE');

      final modern = FakeMcpServer();
      final other = McpClient(modern.url, client: modern.client());
      await other.connect();
      await other.close();
      expect(modern.calls.where((c) => c.method == 'DELETE'), isEmpty);
    });
  });

  group('failures', () {
    test('401 is unauthorized with the challenge', () async {
      final server = FakeMcpServer(requireToken: 'secret-token');
      final client = McpClient(server.url, client: server.client());
      await expectLater(
        client.connect(),
        throwsA(
          isA<McpException>()
              .having((e) => e.code, 'code', 'unauthorized')
              .having((e) => e.status, 'status', 401)
              .having(
                (e) => e.wwwAuthenticate,
                'wwwAuthenticate',
                'Bearer resource_metadata="https://mcp.test/.well-known/'
                    'oauth-protected-resource/mcp", scope="tools"',
              ),
        ),
      );
      expect(server.calls.single.headers['mcp-method'], 'server/discover');
      final authorized = McpClient(
        server.url,
        client: server.client(),
        headers: () async => {'Authorization': 'Bearer secret-token'},
      );
      expect((await authorized.callTool('echo', {'text': 'ok'})).text, 'ok');
    });

    test('403 is forbidden with the challenge', () async {
      final server = FakeMcpServer()
        ..failWith = http.Response(
          '',
          403,
          headers: {
            'www-authenticate':
                'Bearer error="insufficient_scope", scope="tools:write"',
          },
        );
      await expectLater(
        McpClient(server.url, client: server.client()).listTools(),
        throwsA(
          isA<McpException>()
              .having((e) => e.code, 'code', 'forbidden')
              .having((e) => e.status, 'status', 403)
              .having(
                (e) => e.wwwAuthenticate,
                'wwwAuthenticate',
                contains('insufficient_scope'),
              ),
        ),
      );
    });

    test(
      'other statuses are http_error, and redirects are not followed',
      () async {
        final server = FakeMcpServer()
          ..failWith = http.Response('<html>oops</html>', 500);
        await expectLater(
          McpClient(server.url, client: server.client()).connect(),
          _throwsMcp(
            'http_error',
            status: 500,
            message: 'The MCP server answered HTTP 500.',
          ),
        );
        server.failWith = http.Response(
          '',
          307,
          headers: {'location': 'https://elsewhere.test/mcp'},
        );
        await expectLater(
          McpClient(server.url, client: server.client()).listTools(),
          _throwsMcp('http_error', status: 307),
        );
        expect(server.calls.every((c) => c.url.host == 'mcp.test'), true);
        expect(server.calls.every((c) => !c.followRedirects), true);
      },
    );

    test('JSON-RPC errors carry the server message, cut to 300', () async {
      final server = FakeMcpServer(
        callHandler: (name, arguments) => name == 'long'
            ? throw FakeRpcError(-32603, 'x' * 1000)
            : throw const FakeRpcError(-32602, 'Unknown tool: missing'),
      );
      final client = McpClient(server.url, client: server.client());
      await expectLater(
        client.callTool('missing', {}),
        _throwsMcp('rpc_error', status: null, message: 'Unknown tool: missing'),
      );
      await expectLater(
        client.callTool('long', {}),
        _throwsMcp('rpc_error', message: 'x' * 300),
      );
    });

    test('a failed tool is a result, not an exception', () async {
      final server = FakeMcpServer();
      final client = McpClient(server.url, client: server.client());
      final result = await client.callTool('boom', {});
      expect(result.isError, true);
      expect(result.text, 'Boom.');
    });

    test('connection failures are unreachable', () async {
      for (final error in <Object>[
        http.ClientException('Connection refused: secret details'),
        const SocketException('Failed host lookup'),
      ]) {
        var attempts = 0;
        final client = McpClient(
          Uri.parse('https://down.test/mcp'),
          client: MockClient((_) async {
            attempts++;
            throw error;
          }),
        );
        await expectLater(
          client.connect(),
          _throwsMcp(
            'unreachable',
            message: 'The MCP server could not be reached.',
          ),
        );
        // A transport failure says nothing about the era: no initialize.
        expect(attempts, 1);
      }
    });

    test('input requests a background run cannot answer fail', () async {
      final server = FakeMcpServer(
        callHandler: (_, _) => {
          'resultType': 'input_required',
          'inputRequests': {
            'login': {
              'method': 'elicitation/create',
              'params': {
                'message': 'Your name?',
                'requestedSchema': {'type': 'object'},
              },
            },
          },
          'requestState': 'state-1',
        },
      );
      await expectLater(
        McpClient(server.url, client: server.client()).callTool('echo', {}),
        _throwsMcp(
          'input_required',
          message:
              'The tool asked for input that a background run cannot '
              'give.',
        ),
      );
    });

    test('input_required without requests is retried with its state', () async {
      var attempts = 0;
      final server = FakeMcpServer(
        callHandler: (_, _) => ++attempts == 1
            ? {'resultType': 'input_required', 'requestState': 'state-1'}
            : {
                'content': [
                  {'type': 'text', 'text': 'done'},
                ],
              },
      );
      final client = McpClient(server.url, client: server.client());
      expect((await client.callTool('echo', {'text': 'x'})).text, 'done');
      final calls = server.received
          .where((m) => m['method'] == 'tools/call')
          .toList();
      expect(calls, hasLength(2));
      expect(_params(calls[0]).containsKey('requestState'), false);
      expect(_params(calls[1])['requestState'], 'state-1');
      expect(_params(calls[1])['arguments'], {'text': 'x'});
      expect(calls[1]['id'], isNot(calls[0]['id']));
    });

    test('oversized answers are too_large', () async {
      for (final sse in [false, true]) {
        final server = FakeMcpServer(sse: sse);
        final client = McpClient(
          server.url,
          client: server.client(),
          maxResponseBytes: 4000,
        );
        expect(
          (await client.callTool('echo', {'text': 'small'})).text,
          'small',
        );
        await expectLater(
          client.callTool('echo', {'text': 'x' * 5000}),
          _throwsMcp('too_large'),
        );
      }
      final server = FakeMcpServer();
      final declared = McpClient(
        server.url,
        maxResponseBytes: 4000,
        client: MockClient.streaming((request, body) async {
          final response = await server.handle(request, body);
          if (server.received.last['method'] != 'tools/call') return response;
          return http.StreamedResponse(
            response.stream,
            200,
            contentLength: 1 << 30,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await expectLater(
        declared.callTool('echo', {'text': 'x'}),
        _throwsMcp('too_large'),
      );
    });

    test('a tool call past callTimeout times out and aborts', () async {
      final (handler, started) = _hangingTool();
      final server = FakeMcpServer(callHandler: handler);
      final client = McpClient(
        server.url,
        client: server.client(),
        callTimeout: const Duration(milliseconds: 100),
      );
      await client.connect();
      await expectLater(
        client.callTool('echo', {'text': 'x'}),
        _throwsMcp('timeout'),
      );
      await started;
      await Future<void>.delayed(Duration.zero);
      expect(server.aborts, 1);
    });

    test('a server that never answers times out on connect', () async {
      final client = McpClient(
        Uri.parse('https://slow.test/mcp'),
        client: MockClient((_) => Completer<http.Response>().future),
        timeout: const Duration(milliseconds: 50),
      );
      await expectLater(client.connect(), _throwsMcp('timeout'));
    });

    test('a stalled body obeys the timeout too', () async {
      final server = FakeMcpServer();
      final client = McpClient(
        server.url,
        timeout: const Duration(milliseconds: 100),
        client: MockClient.streaming((request, body) async {
          final response = await server.handle(request, body);
          if (server.received.last['method'] != 'tools/list') return response;
          final stalled = StreamController<List<int>>();
          stalled.add(utf8.encode('{"jsonrpc":'));
          return http.StreamedResponse(
            stalled.stream,
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await expectLater(client.listTools(), _throwsMcp('timeout'));
    });

    test('cancelling aborts the call', () async {
      final (handler, started) = _hangingTool();
      final server = FakeMcpServer(callHandler: handler);
      final client = McpClient(server.url, client: server.client());
      final cancel = Completer<void>();
      final call = client.callTool('echo', {
        'text': 'x',
      }, cancel: cancel.future);
      await started.timeout(_wait);
      cancel.complete();
      await expectLater(
        call,
        _throwsMcp('cancelled', message: 'The request was cancelled.'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(server.aborts, 1);
      expect(
        server.received.where((m) => m['method'] == 'notifications/cancelled'),
        isEmpty,
      );
    });

    test('cancelling a legacy call also tells the server', () async {
      final (handler, started) = _hangingTool();
      final server = FakeMcpServer(modern: false, callHandler: handler);
      final client = McpClient(server.url, client: server.client());
      final cancel = Completer<void>();
      final call = client.callTool('echo', {
        'text': 'x',
      }, cancel: cancel.future);
      await started.timeout(_wait);
      cancel.complete();
      await expectLater(call, _throwsMcp('cancelled'));
      final notice = await server
          .waitFor((m) => m['method'] == 'notifications/cancelled')
          .timeout(_wait);
      final request = server.received.firstWhere(
        (m) => m['method'] == 'tools/call',
      );
      expect(notice['params'], {
        'requestId': request['id'],
        'reason': 'Cancelled.',
      });
    });

    test('a cancel during connect cancels without waiting', () async {
      final client = McpClient(
        Uri.parse('https://slow.test/mcp'),
        client: MockClient((_) => Completer<http.Response>().future),
        timeout: const Duration(milliseconds: 300),
      );
      final cancel = Completer<void>();
      final call = client.callTool('echo', {}, cancel: cancel.future);
      cancel.complete();
      await expectLater(call, _throwsMcp('cancelled'));
    });
  });
}
