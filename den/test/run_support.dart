import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A model server that answers chat requests from a script, one reply per
/// request, and records what it was sent.
final class ScriptedUpstream {
  final requests = <Map<String, Object?>>[];
  final replies = <Stream<List<int>> Function(Map<String, Object?> body)>[];
  int status = 200;

  http.Client get client => MockClient.streaming((request, bodyStream) async {
    if (request.url.path.endsWith('/models')) {
      return http.StreamedResponse(
        Stream.value(utf8.encode('{"data":[{"id":"model"}]}')),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    final body =
        jsonDecode(await bodyStream.bytesToString()) as Map<String, Object?>;
    requests.add(body);
    if (status != 200) {
      return http.StreamedResponse(
        Stream.value(utf8.encode('{"error":{"message":"overloaded"}}')),
        status,
      );
    }
    final reply = replies.isEmpty ? textReply('Hello!') : replies.removeAt(0);
    final stream = body['stream'] == true;
    return http.StreamedResponse(
      reply(body),
      200,
      headers: {
        'content-type': stream ? 'text/event-stream' : 'application/json',
      },
    );
  });
}

List<int> sse(Object data) => utf8.encode('data: ${jsonEncode(data)}\n\n');

Stream<List<int>> Function(Map<String, Object?>) textReply(
  String text, {
  String reasoning = '',
}) => (body) async* {
  if (reasoning.isNotEmpty) {
    yield sse({
      'choices': [
        {
          'delta': {'reasoning_content': reasoning},
        },
      ],
    });
  }
  // Split across chunks, the way networks deliver it.
  final bytes = utf8.encode(
    [
      for (final part in [
        text.substring(0, text.length ~/ 2),
        text.substring(text.length ~/ 2),
      ])
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': part},
            },
          ],
        })}\n\n',
    ].join(),
  );
  yield bytes.sublist(0, 7);
  yield bytes.sublist(7);
  yield sse({
    'choices': [
      {'delta': {}, 'finish_reason': 'stop'},
    ],
  });
  yield sse({
    'choices': [],
    'usage': {'prompt_tokens': 30, 'completion_tokens': 5},
  });
  yield utf8.encode('data: [DONE]\n\n');
};

Stream<List<int>> Function(Map<String, Object?>) toolReply(
  String name,
  Map<String, Object?> arguments, {
  String id = 'call_1',
}) => (body) async* {
  final args = jsonEncode(arguments);
  yield sse({
    'choices': [
      {
        'delta': {
          'tool_calls': [
            {
              'index': 0,
              'id': id,
              'type': 'function',
              'function': {'name': name, 'arguments': args.substring(0, 3)},
            },
          ],
        },
      },
    ],
  });
  yield sse({
    'choices': [
      {
        'delta': {
          'tool_calls': [
            {
              'index': 0,
              'function': {'arguments': args.substring(3)},
            },
          ],
        },
      },
    ],
  });
  yield sse({
    'choices': [
      {'delta': {}, 'finish_reason': 'tool_calls'},
    ],
  });
  yield utf8.encode('data: [DONE]\n\n');
};

/// A synced conversation with one user message, as the app pushes it.
List<Map<String, Object?>> conversationChanges({
  String id = 'c1',
  String message = 'u1',
  String text = 'What is the tide?',
}) => [
  {
    'collection': 'conversations',
    'id': id,
    'baseVersion': 0,
    'data': {
      'id': id,
      'title': 'Tides',
      'createdAt': '2026-12-06T01:00:00.000Z',
      'updatedAt': '2026-12-06T01:00:00.000Z',
      'systemPrompt': 'You are Tako.',
      'activeLeafId': message,
      'providerId': 'tako-den',
      'model': 'test/model',
    },
  },
  {
    'collection': 'messages',
    'id': message,
    'baseVersion': 0,
    'data': {
      'id': message,
      'conversationId': id,
      'parentId': null,
      'role': 'user',
      'content': [
        {'type': 'text', 'text': text},
      ],
      'createdAt': '2026-12-06T01:00:00.000Z',
      'timezoneOffsetMinutes': 480,
      'providerId': 'tako-den',
      'model': 'test/model',
      'status': 'done',
      'contextEnvelope': '<context time="09:00"/>',
    },
  },
];
