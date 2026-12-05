import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako_den/src/chat_stream.dart';
import 'package:tako_den/src/network_guard.dart';
import 'package:tako_den/src/run_history.dart';
import 'package:tako_den/src/web_tools.dart';
import 'package:test/test.dart';

Map<String, Object?> message(
  String id,
  String role,
  List<Map<String, Object?>> content, {
  String? parent,
  String status = 'done',
  String? envelope,
}) => {
  'id': id,
  'conversationId': 'c',
  'parentId': parent,
  'role': role,
  'content': content,
  'status': status,
  'contextEnvelope': ?envelope,
};

Map<String, Object?> text(String value) => {'type': 'text', 'text': value};

void main() {
  group('chat stream', () {
    test('reads split server-sent events, reasoning, calls and usage', () async {
      final events = [
        {
          'choices': [
            {
              'delta': {'reasoning': 'Hmm'},
            },
          ],
        },
        {
          'choices': [
            {
              'delta': {
                'content': 'Hi',
                'tool_calls': [
                  {
                    'index': 1,
                    'id': 'b',
                    'function': {'name': 'two', 'arguments': '{}'},
                  },
                  {
                    'index': 0,
                    'id': 'a',
                    'function': {'name': 'one', 'arguments': '{"x"'},
                  },
                ],
              },
            },
          ],
        },
        {
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'function': {'arguments': ':1}'},
                  },
                ],
              },
              'finish_reason': 'tool_calls',
            },
          ],
        },
        {
          'choices': [],
          'usage': {'prompt_tokens': 9, 'completion_tokens': 4},
        },
      ];
      final bytes = utf8.encode(
        '${events.map((e) => 'data:${jsonEncode(e)}\n\n').join()}: comment\n\ndata: [DONE]\n\n',
      );
      // One byte at a time: nothing may depend on chunk boundaries.
      final stream = Stream.fromIterable([
        for (final b in bytes) [b],
      ]);
      final response = ModelResponse();
      await for (final chunk in chatChunks(stream, sse: true)) {
        response.add(chunk);
      }
      expect(response.reasoning, 'Hmm');
      expect(response.text, 'Hi');
      expect(response.finishReason, 'tool_calls');
      expect(response.inputTokens, 9);
      expect(response.outputTokens, 4);
      expect(
        [
          for (final c in response.toolCalls) [c.id, c.name, c.arguments],
        ],
        [
          ['a', 'one', '{"x":1}'],
          ['b', 'two', '{}'],
        ],
      );
    });

    test('reads a whole JSON answer and in-stream errors', () async {
      final whole = ModelResponse();
      await for (final chunk in chatChunks(
        Stream.value(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': 'Done',
                    'tool_calls': [
                      {
                        'id': 'c1',
                        'function': {
                          'name': 'f',
                          'arguments': {'a': 1},
                        },
                      },
                      {
                        'id': 'c2',
                        'function': {'name': 'g', 'arguments': '{}'},
                      },
                    ],
                  },
                  'finish_reason': 'stop',
                },
              ],
            }),
          ),
        ),
        sse: false,
      )) {
        whole.add(chunk);
      }
      expect(whole.text, 'Done');
      expect(whole.completed, isTrue);
      expect(whole.toolCalls.map((c) => '${c.id}:${c.arguments}'), [
        'c1:{"a":1}',
        'c2:{}',
      ]);

      final failed = ModelResponse()
        ..add({
          'error': {'message': 'Context too long'},
        });
      expect(failed.error, 'Context too long');
    });
  });

  group('history', () {
    test('pairs tool calls with results and keeps envelopes and files', () {
      final path = [
        message('u1', 'user', [
          text('Read this'),
          {
            'type': 'file',
            'name': 'notes.txt',
            'path': 'x',
            'mimeType': 'text/plain',
            'extractedText': 'Buy kelp',
          },
          {'type': 'image', 'path': 'y', 'mimeType': 'image/png'},
        ], envelope: '<ctx/>'),
        message('a1', 'assistant', [
          {'type': 'reasoning', 'text': 'secret thoughts'},
          text('Checking.'),
          {'type': 'toolCall', 'id': 't1', 'name': 'look', 'arguments': '{}'},
          {'type': 'toolCall', 'id': 't2', 'name': 'lost', 'arguments': '{}'},
        ], parent: 'u1'),
        message('r1', 'tool', [
          {
            'type': 'toolResult',
            'toolCallId': 't1',
            'toolName': 'look',
            'content': 'Seen',
          },
        ], parent: 'a1'),
        message('a2', 'assistant', [], parent: 'r1', status: 'error'),
        message('a3', 'assistant', [text('All done.')], parent: 'a2'),
      ];
      final out = historyMessages(path);
      expect(out, [
        {
          'role': 'user',
          'content':
              '<ctx/>\nRead this\n\n[File: notes.txt]\nBuy kelp\n\n[Image (only on the phone)]',
        },
        {
          'role': 'assistant',
          'content': 'Checking.',
          'tool_calls': [
            {
              'id': 't1',
              'type': 'function',
              'function': {'name': 'look', 'arguments': '{}'},
            },
          ],
        },
        {'role': 'tool', 'tool_call_id': 't1', 'content': 'Seen'},
        {'role': 'assistant', 'content': 'All done.'},
      ]);
      expect(jsonEncode(out), isNot(contains('secret thoughts')));
    });

    test('leaves out the oldest turns first and never splits a turn', () {
      final path = <Map<String, Object?>>[];
      String? parent;
      for (var i = 0; i < 6; i++) {
        path.add(
          message('u$i', 'user', [text('q$i ${'x' * 100}')], parent: parent),
        );
        path.add(
          message('a$i', 'assistant', [
            text('a$i ${'y' * 100}'),
          ], parent: 'u$i'),
        );
        parent = 'a$i';
      }
      final out = historyMessages(path, budgetChars: 700);
      expect(out.first['content'], startsWith('q'));
      expect(out.last['content'], startsWith('a5'));
      expect(out.length, lessThan(12));
      expect(out.length.isEven, isTrue);

      final huge = [
        message('u', 'user', [text('z' * 5000)]),
      ];
      final cut = historyMessages(huge, budgetChars: 2000);
      expect((cut.single['content'] as String).length, lessThan(2200));
      expect(cut.single['content'], contains('characters left out'));
    });
  });

  group('web tools', () {
    test('html becomes readable text with links', () {
      final (title, body) = htmlToText(
        '<html><head><title> A  page </title><style>p{}</style></head><body>'
        '<header>Site</header><article><h2>Kelp</h2><p>Grows <b>fast</b> in '
        '<a href="https://sea.test">the sea</a>.</p><ul><li>One</li><li>Two</li>'
        '</ul><pre>  code\n  here</pre></article><footer>(c)</footer></body></html>',
      );
      expect(title, 'A page');
      expect(body, contains('## Kelp'));
      expect(body, contains('Grows fast in the sea (https://sea.test).'));
      expect(body, contains('- One\n'));
      expect(body, contains('code'));
      expect(body, isNot(contains('Site')));
      expect(body, isNot(contains('(c)')));
    });

    test('fetch pages long text and refuses private addresses', () async {
      final tools = WebTools(
        MockClient(
          (request) async => http.Response(
            'a' * 25000,
            200,
            headers: {'content-type': 'text/plain'},
          ),
        ),
      );
      final first = await tools.fetch('https://long.test/file.txt');
      expect(first, contains('offset 20000'));
      final second = await tools.fetch(
        'https://long.test/file.txt',
        offset: 20000,
      );
      expect(second, contains('(from character 20000)'));
      expect(second, isNot(contains('more characters')));

      final guarded = WebTools(
        NetworkGuard(
          resolver: (_) async => [InternetAddress('192.168.1.10')],
        ).client(() => false),
      );
      await expectLater(
        guarded.fetch('http://router.test/admin'),
        throwsA(
          isA<WebToolException>().having(
            (e) => e.code,
            'code',
            'private_address',
          ),
        ),
      );
      await expectLater(
        tools.fetch('file:///etc/passwd'),
        throwsA(isA<WebToolException>()),
      );
    });

    test('search reads each service and never follows redirects', () async {
      final requests = <http.Request>[];
      final tools = WebTools(
        MockClient((request) async {
          requests.add(request);
          return switch (request.url.host) {
            'searx.test' => http.Response(
              jsonEncode({
                'results': [
                  {
                    'title': '<b>Kelp</b>',
                    'url': 'https://kelp.test',
                    'content': 'Big',
                  },
                ],
              }),
              200,
            ),
            'api.search.brave.com' => http.Response(
              jsonEncode({
                'web': {
                  'results': [
                    {
                      'title': 'B',
                      'url': 'https://b.test',
                      'description': 'Brave',
                    },
                  ],
                },
              }),
              200,
            ),
            _ => http.Response('', 302, headers: {'location': 'https://x'}),
          };
        }),
      );
      final searx = await tools.search(
        'kelp',
        kind: 'searxng',
        baseUrl: 'https://searx.test',
        apiKey: '',
      );
      expect(searx.single.title, 'Kelp');
      expect(searx.single.url, 'https://kelp.test');
      expect(requests.last.url.queryParameters, {
        'q': 'kelp',
        'format': 'json',
      });
      final brave = await tools.search(
        'kelp',
        kind: 'brave',
        baseUrl: '',
        apiKey: 'key',
      );
      expect(brave.single.snippet, 'Brave');
      expect(requests.last.headers['X-Subscription-Token'], 'key');
      await expectLater(
        tools.search('kelp', kind: 'tavily', baseUrl: '', apiKey: 'k'),
        throwsA(isA<WebToolException>()),
      );
      expect(requests, hasLength(3));
    });
  });
}
