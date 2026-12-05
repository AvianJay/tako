import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako_den/tako_den.dart';
import 'package:tako_den/src/runs.dart';
import 'package:test/test.dart';

import 'run_support.dart';
import 'support.dart';

void main() {
  late Harness h;
  late ScriptedUpstream upstream;
  late String token;
  late User ana;
  final webRequests = <http.Request>[];

  setUp(() async {
    upstream = ScriptedUpstream();
    webRequests.clear();
    h = Harness(
      upstream: upstream.client,
      web: MockClient((request) async {
        webRequests.add(request);
        if (request.url.path == '/moved') {
          return http.Response('', 302, headers: {'location': '/page'});
        }
        return http.Response(
          '<html><head><title>Tide tables</title><script>x()</script></head>'
          '<body><nav>menu</nav><main><h1>Tides</h1><p>High tide at '
          '<a href="https://tides.test/9">9:00</a>.</p></main></body></html>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
    );
    await h.provider();
    ana = h.addUser('ana');
    token = h.token(ana);
  });

  tearDown(() => h.close());

  Future<void> push(List<Map<String, Object?>> changes) async {
    final result = await h.jsonCall(
      'POST',
      'v1/sync/push',
      token: token,
      data: {'changes': changes},
    );
    for (final r in result['results'] as List) {
      expect((r as Map)['status'], 'ok');
    }
  }

  Future<void> conversation({
    String id = 'c1',
    String message = 'u1',
    String text = 'What is the tide?',
  }) => push(conversationChanges(id: id, message: message, text: text));

  Future<Map<String, Object?>> start(Map<String, Object?> body) =>
      h.jsonCall('POST', 'v1/runs', token: token, data: body, status: 202);

  Future<Map<String, Object?>> finished(String id) async {
    for (var i = 0; i < 400; i++) {
      final run = await h.jsonCall('GET', 'v1/runs/$id', token: token);
      if (!{'queued', 'running'}.contains(run['status'])) return run;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('run $id did not finish');
  }

  Map<String, Object?> record(String collection, String id) =>
      h.store.record(ana, collection, id)!.data as Map<String, Object?>;

  test('a run answers a synced message and writes the reply back', () async {
    await conversation();
    upstream.replies.add(textReply('High tide at nine.', reasoning: 'Look.'));
    final created = await start({'conversationId': 'c1'});
    expect(created['status'], anyOf('queued', 'running'));
    expect(created['model'], 'test/model');
    expect(created['parentId'], 'u1');
    final run = await finished(created['id'] as String);
    expect(run['status'], 'done', reason: jsonEncode(run));
    expect(run['messageIds'], hasLength(1));
    expect(run['usage'], {'inputTokens': 30, 'outputTokens': 5});

    final reply = record('messages', run['leafId'] as String);
    expect(reply['role'], 'assistant');
    expect(reply['parentId'], 'u1');
    expect(reply['providerId'], 'tako-den');
    expect(reply['model'], 'test/model');
    expect(reply['status'], 'done');
    expect(reply['timezoneOffsetMinutes'], 480);
    expect(reply['usage'], {
      'inputTokens': 30,
      'outputTokens': 5,
      'totalTokens': 35,
    });
    final content = reply['content'] as List;
    expect(content.first, containsPair('type', 'reasoning'));
    expect(content.last, {'type': 'text', 'text': 'High tide at nine.'});
    expect(record('conversations', 'c1')['activeLeafId'], reply['id']);
    expect(
      h.store.record(ana, 'messages', reply['id'] as String)!.deviceId,
      runDeviceId,
    );

    final request = upstream.requests.single;
    expect(request['model'], 'model');
    expect(request['stream'], isTrue);
    final messages = request['messages'] as List;
    final system = (messages.first as Map)['content'] as String;
    expect(system, startsWith('You are Tako.'));
    expect(system, contains('UTC+08:00'));
    expect(messages[1], {
      'role': 'user',
      'content': '<context time="09:00"/>\nWhat is the tide?',
    });
    // Without tools turned on by the admin's settings, web_fetch is offered.
    expect(
      [
        for (final t in request['tools'] as List)
          ((t as Map)['function'] as Map)['name'],
      ],
      ['web_fetch'],
    );

    final runs = await h.jsonCall('GET', 'v1/runs', token: token);
    expect((runs['runs'] as List).single, containsPair('status', 'done'));
    final active = await h.jsonCall('GET', 'v1/runs?active=1', token: token);
    expect(active['runs'], isEmpty);
  });

  test('tool calls run on the server and the model continues', () async {
    await conversation();
    upstream.replies
      ..add(toolReply('web_fetch', {'url': 'https://tides.test/moved'}))
      ..add(textReply('It is at 9:00.'));
    final created = await start({'conversationId': 'c1'});
    final run = await finished(created['id'] as String);
    expect(run['status'], 'done', reason: jsonEncode(run));
    expect(run['toolCalls'], 1);
    expect(run['steps'], 2);
    final ids = (run['messageIds'] as List).cast<String>();
    expect(ids, hasLength(3));
    final call = record('messages', ids[0]);
    expect((call['content'] as List).single, {
      'type': 'toolCall',
      'id': 'call_1',
      'name': 'web_fetch',
      'arguments': '{"url":"https://tides.test/moved"}',
    });
    final result = record('messages', ids[1]);
    expect(result['role'], 'tool');
    expect(result['parentId'], ids[0]);
    final block = (result['content'] as List).single as Map;
    expect(block['toolCallId'], 'call_1');
    expect(block['toolName'], 'web_fetch');
    expect(block['content'], contains('Title: Tide tables'));
    expect(
      block['content'],
      contains('High tide at 9:00 (https://tides.test/9)'),
    );
    expect(block['content'], isNot(contains('menu')));
    expect(webRequests.map((r) => r.url.path), ['/moved', '/page']);
    expect(record('messages', ids[2])['parentId'], ids[1]);

    final second = upstream.requests[1]['messages'] as List;
    expect(second[2], {
      'role': 'assistant',
      'content': null,
      'tool_calls': [
        {
          'id': 'call_1',
          'type': 'function',
          'function': {
            'name': 'web_fetch',
            'arguments': '{"url":"https://tides.test/moved"}',
          },
        },
      ],
    });
    expect((second[3] as Map)['role'], 'tool');
    expect((second[3] as Map)['tool_call_id'], 'call_1');
  });

  test('live viewers get a snapshot, text, messages and the end', () async {
    await conversation();
    final gate = Completer<void>();
    upstream.replies.add((body) async* {
      yield sse({
        'choices': [
          {
            'delta': {'content': 'Partly '},
          },
        ],
      });
      await gate.future;
      yield* textReply('there.')(body);
    });
    final created = await start({'conversationId': 'c1'});
    final id = created['id'] as String;
    // Wait until the first words are in.
    for (var i = 0; i < 200; i++) {
      final run = await h.jsonCall('GET', 'v1/runs/$id', token: token);
      if (run['activity'] == 'writing') break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final response = await h.call('GET', 'v1/runs/$id/events', token: token);
    expect(response.headers['content-type'], 'text/event-stream');
    final text = StringBuffer();
    final done = Completer<void>();
    response
        .read()
        .transform(utf8.decoder)
        .listen(text.write, onDone: done.complete);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    gate.complete();
    await done.future.timeout(const Duration(seconds: 5));
    final events = text.toString();
    expect(events, startsWith('event: snapshot\n'));
    expect(events, contains('Partly '));
    expect(events, contains('event: delta\n'));
    expect(events, contains('event: message\n'));
    expect(events.trim(), contains('event: end\n'));

    // A viewer arriving after the end gets the final state at once.
    final late = await h.call('GET', 'v1/runs/$id/events', token: token);
    final body = await late.readAsString();
    expect(body, contains('event: snapshot'));
    expect(body, contains('"status":"done"'));
    expect(body, contains('event: end'));
  });

  test('stopping keeps what was written as a stopped message', () async {
    await conversation();
    final never = StreamController<List<int>>();
    upstream.replies.add((body) {
      never.add(
        sse({
          'choices': [
            {
              'delta': {'content': 'Half an ans'},
            },
          ],
        }),
      );
      return never.stream;
    });
    final created = await start({'conversationId': 'c1'});
    final id = created['id'] as String;
    for (var i = 0; i < 200; i++) {
      final run = await h.jsonCall('GET', 'v1/runs/$id', token: token);
      if (run['activity'] == 'writing') break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final stopped = await h.jsonCall('POST', 'v1/runs/$id/stop', token: token);
    expect(stopped['status'], 'stopped');
    final message = record('messages', stopped['leafId'] as String);
    expect(message['status'], 'stopped');
    expect((message['content'] as List).single, {
      'type': 'text',
      'text': 'Half an ans',
    });
    await never.close();
    // Stopping again changes nothing.
    final again = await h.jsonCall('POST', 'v1/runs/$id/stop', token: token);
    expect(again['status'], 'stopped');
  });

  test('runs wait their turn and one conversation runs once', () async {
    await h.jsonCall(
      'PATCH',
      'v1/admin/settings',
      asAdmin: true,
      data: {
        'runs': {'maxPerUser': 1},
      },
    );
    await conversation();
    await conversation(id: 'c2', message: 'u2');
    final gate = Completer<void>();
    upstream.replies
      ..add((body) async* {
        await gate.future;
        yield* textReply('First.')(body);
      })
      ..add(textReply('Second.'));
    final first = await start({'conversationId': 'c1'});
    await h.expectError(
      'POST',
      'v1/runs',
      409,
      'run_active',
      token: token,
      data: {'conversationId': 'c1'},
    );
    final second = await start({'conversationId': 'c2'});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      (await h.jsonCall(
        'GET',
        'v1/runs/${second['id']}',
        token: token,
      ))['status'],
      'queued',
    );
    final active = await h.jsonCall('GET', 'v1/runs?active=1', token: token);
    expect(active['runs'], hasLength(2));
    gate.complete();
    expect((await finished(first['id'] as String))['status'], 'done');
    expect((await finished(second['id'] as String))['status'], 'done');
  });

  test(
    'runs refuse unknown conversations, models and users without the permission',
    () async {
      await h.expectError(
        'POST',
        'v1/runs',
        404,
        'not_found',
        token: token,
        data: {'conversationId': 'nope'},
      );
      await conversation();
      await h.expectError(
        'POST',
        'v1/runs',
        404,
        'model_not_found',
        token: token,
        data: {'conversationId': 'c1', 'model': 'other/model'},
      );
      await h.expectError(
        'POST',
        'v1/runs',
        404,
        'not_found',
        token: token,
        data: {'conversationId': 'c1', 'parentId': 'missing'},
      );
      await h.jsonCall(
        'PATCH',
        'v1/admin/users/${ana.id}',
        asAdmin: true,
        data: {
          'permissions': {'cloudRuns': false},
        },
      );
      await h.expectError(
        'POST',
        'v1/runs',
        403,
        'forbidden',
        token: token,
        data: {'conversationId': 'c1'},
      );
      await h.jsonCall(
        'PATCH',
        'v1/admin/users/${ana.id}',
        asAdmin: true,
        data: {
          'permissions': {'cloudRuns': null},
        },
      );
      await h.jsonCall(
        'PATCH',
        'v1/admin/settings',
        asAdmin: true,
        data: {
          'runs': {'enabled': false},
        },
      );
      await h.expectError(
        'POST',
        'v1/runs',
        403,
        'runs_disabled',
        token: token,
        data: {'conversationId': 'c1'},
      );
      final info = await h.jsonCall('GET', 'v1/info');
      expect(info['features'], isNot(contains('runs')));
      await h.expectError(
        'GET',
        'v1/runs/whatever',
        404,
        'not_found',
        token: token,
      );
    },
  );

  test('upstream failures end the run with an error message', () async {
    await conversation();
    upstream.status = 500;
    final created = await start({'conversationId': 'c1'});
    final run = await finished(created['id'] as String);
    expect(run['status'], 'error');
    expect(run['error'], {
      'code': 'upstream_error',
      'message': 'Upstream returned HTTP 500.',
    });
    final message = record('messages', run['leafId'] as String);
    expect(message['status'], 'error');
    expect(message['error'], 'Upstream returned HTTP 500.');
  });

  test('a run can name the conversation', () async {
    await conversation();
    upstream.replies
      ..add(textReply('High tide is at nine.'))
      ..add(
        (body) => Stream.value(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': '"Tide times"'},
                  'finish_reason': 'stop',
                },
              ],
            }),
          ),
        ),
      );
    final created = await start({
      'conversationId': 'c1',
      'generateTitle': true,
      'tools': false,
    });
    final run = await finished(created['id'] as String);
    expect(run['status'], 'done');
    expect(upstream.requests.first.containsKey('tools'), isFalse);
    expect(upstream.requests.last['stream'], isFalse);
    expect(record('conversations', 'c1')['title'], 'Tide times');
  });

  test(
    'a restart marks running runs interrupted and starts queued ones',
    () async {
      await conversation();
      await conversation(id: 'c2', message: 'u2');
      final at = DateTime.now().toUtc().toIso8601String();
      Map<String, Object?> run(String id, String conversation, String parent) =>
          {
            'id': id,
            'conversationId': conversation,
            'parentId': parent,
            'model': 'test/model',
            'status': id == 'r1' ? 'running' : 'queued',
            'error': null,
            'title': '',
            'tools': [],
            'connectors': [],
            'messageIds': [],
            'leafId': null,
            'steps': 0,
            'toolCalls': 0,
            'usage': {'inputTokens': 0, 'outputTokens': 0},
            'activity': null,
            'activeTool': null,
            'createdAt': at,
            'startedAt': null,
            'finishedAt': null,
            'updatedAt': at,
            '_request': {'tools': false},
          };
      for (final (id, conversation, parent) in [
        ('r1', 'c1', 'u1'),
        ('r2', 'c2', 'u2'),
      ]) {
        h.store.db.execute(
          'INSERT INTO runs (id, user_id, conversation_id, status, data, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            ana.id,
            conversation,
            id == 'r1' ? 'running' : 'queued',
            jsonEncode(run(id, conversation, parent)),
            1,
            1,
          ],
        );
      }
      h.server.runs.recover();
      final interrupted = await h.jsonCall('GET', 'v1/runs/r1', token: token);
      expect(interrupted['status'], 'error');
      expect((interrupted['error'] as Map)['code'], 'interrupted');
      expect(interrupted.containsKey('_request'), isFalse);
      expect((await finished('r2'))['status'], 'done');
    },
  );

  test('admin settings validate run, web tool and search options', () async {
    final settings = await h.jsonCall(
      'GET',
      'v1/admin/settings',
      asAdmin: true,
    );
    expect(settings['runs'], {
      'enabled': true,
      'maxPerUser': 3,
      'maxTotal': 10,
      'maxSteps': 24,
    });
    expect(settings['search'], {
      'kind': 'none',
      'baseUrl': '',
      'resultCount': 5,
      'hasApiKey': false,
    });
    for (final (bad, code) in [
      (
        {
          'runs': {'maxPerUser': 0},
        },
        'invalid_request',
      ),
      (
        {
          'runs': {'maxSteps': 'ten'},
        },
        'invalid_request',
      ),
      (
        {
          'runs': {'other': 1},
        },
        'invalid_request',
      ),
      (
        {
          'webTools': {'fetch': 'yes'},
        },
        'invalid_request',
      ),
      (
        {
          'search': {'kind': 'altavista'},
        },
        'invalid_request',
      ),
      (
        {
          'search': {'resultCount': 11},
        },
        'invalid_request',
      ),
      (
        {
          'search': {'baseUrl': 'ftp://x'},
        },
        'invalid_url',
      ),
    ]) {
      await h.expectError(
        'PATCH',
        'v1/admin/settings',
        400,
        code,
        asAdmin: true,
        data: bad,
      );
    }
    final patched = await h.jsonCall(
      'PATCH',
      'v1/admin/settings',
      asAdmin: true,
      data: {
        'search': {'kind': 'brave', 'apiKey': 'brave-secret'},
        'webTools': {'fetch': false},
      },
    );
    expect(patched['search'], containsPair('hasApiKey', true));
    expect(jsonEncode(patched), isNot(contains('brave-secret')));
    expect(
      h.store.db.select('SELECT data FROM settings').single['data'],
      isNot(contains('brave-secret')),
    );
    final info = await h.jsonCall('GET', 'v1/info');
    expect(info['features'], containsAll(['runs', 'web_search']));
    expect(info['features'], isNot(contains('web_fetch')));
    final tools = await h.jsonCall('GET', 'v1/tools', token: token);
    expect(tools['tools'], [
      {
        'name': 'web_fetch',
        'description': 'Read a web page.',
        'available': false,
      },
      {
        'name': 'web_search',
        'description': 'Search the web.',
        'available': true,
      },
    ]);
  });
}
