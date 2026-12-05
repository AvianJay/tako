import 'dart:convert';

import 'store.dart';

/// The longest history sent to a model, in characters (about 100,000
/// tokens). Older turns are left out first.
const historyBudgetChars = 400000;

/// The messages from the root of a conversation to [leafId], oldest first,
/// as the app stores them. Stops at a missing parent or a loop (records come
/// from other devices).
List<Map<String, Object?>> messagePath(
  Store store,
  User user,
  String conversationId,
  String? leafId, {
  int limit = 5000,
}) {
  final path = <Map<String, Object?>>[];
  final seen = <String>{};
  var id = leafId;
  while (id != null && seen.add(id) && path.length < limit) {
    final record = store.record(user, 'messages', id);
    final data = record?.data;
    if (record == null || record.deleted || data is! Map<String, Object?>) {
      break;
    }
    if (data['conversationId'] != conversationId) break;
    path.add(data);
    id = data['parentId'] as String?;
  }
  return path.reversed.toList();
}

String _blockText(Object? block) =>
    block is Map && block['type'] == 'text' && block['text'] is String
    ? block['text'] as String
    : '';

/// The text of a message's `text` blocks.
String messageText(Map<String, Object?> message) =>
    ((message['content'] as List?) ?? const []).map(_blockText).join();

/// Turns the app's messages into chat-completions messages, as the app's
/// own request builder does: user text with its context envelope, the text
/// of attached files, assistant text, and only tool calls whose results
/// follow (providers reject unpaired ones). Reasoning is not sent back.
List<Map<String, Object?>> historyMessages(
  List<Map<String, Object?>> path, {
  int budgetChars = historyBudgetChars,
}) {
  final paired = <String, Set<String>>{};
  for (var i = 0; i + 1 < path.length; i++) {
    final assistant = path[i];
    final results = path[i + 1];
    if (assistant['role'] != 'assistant' ||
        results['role'] != 'tool' ||
        results['parentId'] != assistant['id'] ||
        results['status'] == 'streaming') {
      continue;
    }
    final resultIds = {
      for (final block in (results['content'] as List?) ?? const [])
        if (block is Map && block['type'] == 'toolResult')
          '${block['toolCallId']}',
    };
    final completed = {
      for (final block in (assistant['content'] as List?) ?? const [])
        if (block is Map &&
            block['type'] == 'toolCall' &&
            '${block['id']}'.isNotEmpty &&
            resultIds.contains('${block['id']}') &&
            _isJsonObject(block['arguments']))
          '${block['id']}',
    };
    paired['${assistant['id']}'] = completed;
    paired['${results['id']}'] = completed;
  }

  // Each turn starts at a user message, so cutting between turns never
  // separates a tool call from its result.
  final turns = <List<Map<String, Object?>>>[];
  for (final message in path) {
    final converted = _convert(message, paired['${message['id']}'] ?? {});
    if (converted.isEmpty) continue;
    if (message['role'] == 'user' || turns.isEmpty) turns.add([]);
    turns.last.addAll(converted);
  }
  var size = 0;
  var first = turns.length;
  while (first > 0) {
    final turnSize = turns[first - 1].fold<int>(0, (n, m) => n + _size(m));
    if (first < turns.length && size + turnSize > budgetChars) break;
    size += turnSize;
    first--;
  }
  final kept = [for (final turn in turns.skip(first)) ...turn];
  if (size > budgetChars) _shrink(kept, budgetChars);
  return kept;
}

bool _isJsonObject(Object? arguments) {
  if (arguments is! String) return false;
  try {
    return jsonDecode(arguments.isEmpty ? '{}' : arguments) is Map;
  } on FormatException {
    return false;
  }
}

List<Map<String, Object?>> _convert(
  Map<String, Object?> message,
  Set<String> paired,
) {
  final content = (message['content'] as List?) ?? const [];
  switch (message['role']) {
    case 'user':
      final parts = <String>[];
      final text = content.map(_blockText).join();
      final envelope = message['contextEnvelope'];
      parts.add(
        envelope is String && envelope.isNotEmpty ? '$envelope\n$text' : text,
      );
      for (final block in content) {
        if (block is! Map) continue;
        if (block['type'] == 'file') {
          final extracted = block['extractedText'];
          parts.add(
            extracted is String && extracted.isNotEmpty
                ? '[File: ${block['name']}]\n$extracted'
                : '[File: ${block['name']} (its content is only on the phone)]',
          );
        } else if (block['type'] == 'image') {
          parts.add('[Image (only on the phone)]');
        }
      }
      final joined = parts.where((p) => p.trim().isNotEmpty).join('\n\n');
      return joined.isEmpty
          ? const []
          : [
              {'role': 'user', 'content': joined},
            ];
    case 'assistant':
      if (message['status'] == 'streaming') return const [];
      final text = content.map(_blockText).join();
      final calls = [
        for (final block in content)
          if (block is Map &&
              block['type'] == 'toolCall' &&
              paired.contains('${block['id']}'))
            {
              'id': '${block['id']}',
              'type': 'function',
              'function': {
                'name': '${block['name']}',
                'arguments': (block['arguments'] as String).isEmpty
                    ? '{}'
                    : block['arguments'],
              },
            },
      ];
      if (text.trim().isEmpty && calls.isEmpty) return const [];
      return [
        {
          'role': 'assistant',
          'content': text.trim().isEmpty ? null : text,
          if (calls.isNotEmpty) 'tool_calls': calls,
        },
      ];
    case 'tool':
      return [
        for (final block in content)
          if (block is Map &&
              block['type'] == 'toolResult' &&
              paired.contains('${block['toolCallId']}'))
            {
              'role': 'tool',
              'tool_call_id': '${block['toolCallId']}',
              'content': _resultText(block),
            },
      ];
  }
  return const [];
}

String _resultText(Map block) {
  final text = block['content'] is String ? block['content'] as String : '';
  final attachments = (block['attachments'] as List?)?.length ?? 0;
  final note = attachments == 0
      ? ''
      : '\n[$attachments attachment(s) only on the phone]';
  return text.isEmpty && note.isEmpty ? '(no output)' : '$text$note';
}

int _size(Map<String, Object?> message) {
  var size = (message['content'] as String?)?.length ?? 0;
  for (final call in (message['tool_calls'] as List?) ?? const []) {
    size += ((call as Map)['function'] as Map)['arguments'].toString().length;
  }
  return size + 20;
}

/// The newest turn alone is too long: cut its longest messages.
void _shrink(List<Map<String, Object?>> messages, int budget) {
  var total = messages.fold<int>(0, (n, m) => n + _size(m));
  final order = [...messages]..sort((a, b) => _size(b).compareTo(_size(a)));
  for (final message in order) {
    if (total <= budget) return;
    final content = message['content'];
    if (content is! String || content.length < 2000) continue;
    final keep = (content.length - (total - budget)).clamp(
      1000,
      content.length,
    );
    message['content'] =
        '${content.substring(0, keep)}\n[… ${content.length - keep} characters left out]';
    total -= content.length - keep;
  }
}
