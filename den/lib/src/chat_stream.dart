import 'dart:async';
import 'dart:convert';

/// One tool call as the model finished asking for it.
final class ModelToolCall {
  ModelToolCall(this.id, this.name, this.arguments);
  final String id;
  final String name;

  /// Raw JSON text, as produced by the model.
  final String arguments;
}

/// A chat-completions response put together from its stream: what the
/// model wrote, the tools it asked for and how it ended.
final class ModelResponse {
  final _text = StringBuffer();
  final _reasoning = StringBuffer();
  final _calls = <_CallBuilder>[];
  int? inputTokens;
  int? outputTokens;
  String? finishReason;

  /// The upstream reported an error inside the stream.
  String? error;

  /// The stream ended with `[DONE]`, a finish reason or a whole JSON body.
  bool completed = false;

  String get text => _text.toString();
  String get reasoning => _reasoning.toString();

  List<ModelToolCall> get toolCalls => [
    for (final (index, call) in _calls.indexed)
      if (call.name.isNotEmpty)
        ModelToolCall(
          call.id.isEmpty ? 'call_$index' : call.id,
          call.name.toString(),
          call.arguments.isEmpty ? '{}' : call.arguments.toString(),
        ),
  ];

  /// Applies one decoded chunk (or a whole non-streamed body) and returns
  /// the text and reasoning it added, for live viewers.
  ({String text, String reasoning, List<int> newCalls}) add(Map chunk) {
    var addedText = '';
    var addedReasoning = '';
    final newCalls = <int>[];
    final upstreamError = chunk['error'];
    if (upstreamError is Map) {
      error = upstreamError['message'] is String
          ? upstreamError['message'] as String
          : 'The model provider reported an error.';
    } else if (upstreamError is String) {
      error = upstreamError;
    }
    final usage = chunk['usage'];
    if (usage is Map) {
      if (usage['prompt_tokens'] case final int value) inputTokens = value;
      if (usage['completion_tokens'] case final int value) {
        outputTokens = value;
      }
    }
    final choices = chunk['choices'];
    if (choices is List && choices.isNotEmpty && choices.first is Map) {
      final choice = choices.first as Map;
      // A whole response carries `message`; a stream chunk `delta`.
      final whole = choice['message'];
      final delta = whole is Map ? whole : choice['delta'];
      if (whole is Map) completed = true;
      if (delta is Map) {
        if (delta['content'] case final String text) {
          _text.write(text);
          addedText = text;
        }
        final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
        if (reasoning is String) {
          _reasoning.write(reasoning);
          addedReasoning = reasoning;
        }
        final calls = delta['tool_calls'];
        if (calls is List) {
          for (final (position, item) in calls.indexed) {
            if (item is! Map) continue;
            final slot = _slot(item, position, whole: whole is Map);
            if (slot.isNew) newCalls.add(slot.index);
            final call = _calls[slot.index];
            if (item['id'] case final String id when id.isNotEmpty) {
              call.id = id;
            }
            final function = item['function'];
            if (function is Map) {
              if (function['name'] case final String name) {
                call.name.write(name);
              }
              final arguments = function['arguments'];
              if (arguments is String) {
                call.arguments.write(arguments);
              } else if (arguments is Map) {
                // Some servers send parsed arguments.
                call.arguments.write(jsonEncode(arguments));
              }
            }
          }
        }
      }
      if (choice['finish_reason'] case final String reason) {
        finishReason = reason;
        completed = true;
      }
    }
    return (text: addedText, reasoning: addedReasoning, newCalls: newCalls);
  }

  /// Finds the call a tool-call delta continues. Streams name it by `index`;
  /// some servers leave the index out and send each call whole.
  ({int index, bool isNew}) _slot(
    Map item,
    int position, {
    required bool whole,
  }) {
    final index = item['index'];
    if (index is int && index >= 0 && index < 128 && !whole) {
      while (_calls.length <= index) {
        _calls.add(_CallBuilder());
      }
      final isNew = _calls[index].fresh;
      _calls[index].fresh = false;
      return (index: index, isNew: isNew);
    }
    final id = item['id'];
    final existing = id is String && id.isNotEmpty
        ? _calls.indexWhere((c) => c.id == id)
        : -1;
    if (existing >= 0) return (index: existing, isNew: false);
    if (!whole && id is! String && _calls.isNotEmpty) {
      return (index: _calls.length - 1, isNew: false);
    }
    _calls.add(_CallBuilder()..fresh = false);
    return (index: _calls.length - 1, isNew: true);
  }
}

final class _CallBuilder {
  String id = '';
  final name = StringBuffer();
  final arguments = StringBuffer();
  bool fresh = true;
}

/// Decodes a chat-completions response body into JSON chunks: server-sent
/// events when [sse] (until `[DONE]`), otherwise one JSON object. Lines that
/// are not JSON are skipped, as some servers send keep-alive text.
Stream<Map> chatChunks(Stream<List<int>> bytes, {required bool sse}) async* {
  if (!sse) {
    final text = await utf8.decodeStream(bytes);
    final value = jsonDecode(text);
    if (value is Map) yield value;
    return;
  }
  final data = StringBuffer();
  await for (final line
      in bytes.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.isEmpty) {
      if (data.isEmpty) continue;
      final payload = data.toString();
      data.clear();
      if (payload.trim() == '[DONE]') return;
      final value = _tryDecode(payload);
      if (value is Map) yield value;
      continue;
    }
    if (line.startsWith(':')) continue;
    if (line.startsWith('data:')) {
      if (data.isNotEmpty) data.write('\n');
      data.write(line.substring(5).trimLeft());
    }
  }
  if (data.isNotEmpty && data.toString().trim() != '[DONE]') {
    final value = _tryDecode(data.toString());
    if (value is Map) yield value;
  }
}

Object? _tryDecode(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}
