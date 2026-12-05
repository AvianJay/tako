import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../chat/content_block.dart';
import '../chat/message.dart';
import '../util/json.dart';
import 'den_account.dart';
import 'den_client.dart';

/// What the Den is writing for a conversation, shown after the stored
/// messages until they arrive by sync.
@immutable
final class RemoteReply {
  const RemoteReply({
    required this.conversationId,
    required this.runId,
    this.pending = const [],
    this.queued = false,
    this.activity,
    this.running = true,
  });

  final String conversationId;
  final String runId;

  /// Messages written or being written, oldest first. One still being
  /// written is last, with status streaming.
  final List<ChatMessage> pending;
  final bool queued;

  /// `thinking`, `writing` or `tool` while running.
  final String? activity;

  /// False once the run ended; its last messages may still be syncing.
  final bool running;

  /// The pending messages that continue [path], without those already
  /// [stored] on this device.
  Iterable<ChatMessage> after(
    List<ChatMessage> path,
    bool Function(String id) stored,
  ) sync* {
    var tail = path.lastOrNull?.id;
    for (final message in pending) {
      if (stored(message.id)) continue;
      if (message.parentId != tail) return;
      yield message;
      tail = message.id;
    }
  }
}

/// A cloud run as its event stream shows it: the messages it wrote and the
/// one it is writing. Reconnects until the run ends or [dispose].
final class DenRunLive extends ChangeNotifier {
  DenRunLive(this._client, DenRun run) : _run = run {
    _leaf = run.leafId ?? run.parentId;
    unawaited(_listen());
  }

  final DenClient _client;
  DenRun _run;
  DenRun get run => _run;

  /// Where the next message attaches: the last one written.
  String? _leaf;
  final _written = <ChatMessage>[];

  // Tool results as they finish, before their message is written.
  String? _resultsId;
  String? _resultsParent;
  final _results = <ToolResultBlock>[];

  String? _partialId;
  String? _partialParent;
  DateTime _partialAt = DateTime.now();
  String _text = '';
  String _reasoning = '';

  bool ended = false;
  bool _disposed = false;
  final _stop = Completer<void>();
  RemoteReply? _reply;

  /// Bumped when [reply] changes; text arriving only changes [partial].
  int revision = 0;

  String get conversationId => _run.conversationId;

  /// The message being written, with everything received so far.
  ChatMessage? get partial {
    final id = _partialId;
    if (id == null) return null;
    return ChatMessage(
      id: id,
      conversationId: conversationId,
      parentId: _partialParent,
      role: MessageRole.assistant,
      content: [
        if (_reasoning.isNotEmpty) ReasoningBlock(text: _reasoning),
        if (_text.isNotEmpty) TextBlock(_text),
      ],
      createdAt: _partialAt,
      timezoneOffsetMinutes: _partialAt.timeZoneOffset.inMinutes,
      providerId: DenAccount.providerId,
      model: _run.model,
      status: MessageStatus.streaming,
    );
  }

  RemoteReply get reply => _reply ??= RemoteReply(
    conversationId: conversationId,
    runId: _run.id,
    pending: [
      ..._written,
      if (_resultsId case final id? when _results.isNotEmpty)
        ChatMessage(
          id: id,
          conversationId: conversationId,
          parentId: _resultsParent,
          role: MessageRole.tool,
          content: _results,
          createdAt: DateTime.now(),
          timezoneOffsetMinutes: DateTime.now().timeZoneOffset.inMinutes,
          providerId: DenAccount.providerId,
          model: _run.model,
        ),
      ?partial,
    ],
    queued: _run.status == 'queued',
    activity: _run.activity,
    running: !ended && _run.active,
  );

  void _changed() {
    _reply = null;
    revision++;
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  void _clearPartial() {
    _partialId = null;
    _partialParent = null;
    _text = '';
    _reasoning = '';
  }

  void _setRun(Object? json) {
    final value = asMap(json);
    if (value == null) return;
    final next = DenRun.fromJson(value);
    if (next.leafId != null) _leaf = next.leafId;
    _run = next;
  }

  Future<void> _listen() async {
    var backoff = const Duration(seconds: 1);
    while (!_disposed && !ended) {
      try {
        await for (final event in _client.runEvents(
          _run.id,
          cancel: _stop.future,
        )) {
          backoff = const Duration(seconds: 1);
          _apply(event);
          if (ended || _disposed) break;
        }
      } on DenException catch (e) {
        // The run is gone (pruned, or another account): nothing to follow.
        if (e.status == 404 || e.status == 401) {
          ended = true;
          _changed();
          _emit();
          break;
        }
      } on Object {
        // Offline or the server restarted; try again below.
      }
      if (_disposed || ended) break;
      final waited = Completer<void>();
      final timer = Timer(backoff, waited.complete);
      await Future.any([waited.future, _stop.future]);
      timer.cancel();
      backoff = Duration(seconds: min(backoff.inSeconds * 2, 30));
    }
  }

  void _apply(DenEvent event) {
    final data = event.data;
    switch (event.name) {
      case 'snapshot':
        _setRun(data['run']);
        _clearPartial();
        if (asMap(data['partial']) case final partial?) {
          _partialId = asString(partial['id']);
          _partialParent = _leaf;
          _partialAt = DateTime.now();
          for (final block in asList(partial['content']) ?? const []) {
            final map = asMap(block);
            if (map?['type'] == 'text') _text += asString(map?['text']) ?? '';
            if (map?['type'] == 'reasoning') {
              _reasoning += asString(map?['text']) ?? '';
            }
          }
        }
        _changed();
      case 'delta':
        final id = asString(data['messageId']);
        if (id == null) return;
        if (id != _partialId) {
          _clearPartial();
          _partialId = id;
          _partialParent = _leaf;
          _partialAt = DateTime.now();
          _changed();
        }
        _text += asString(data['text']) ?? '';
        _reasoning += asString(data['reasoning']) ?? '';
      case 'tool_result':
        final id = asString(data['messageId']);
        final callId = asString(data['toolCallId']);
        if (id == null || callId == null) return;
        if (id != _resultsId) {
          _resultsId = id;
          _resultsParent = _leaf;
          _results.clear();
        }
        _results.add(
          ToolResultBlock(
            toolCallId: callId,
            toolName: asString(data['name']) ?? '',
            content: asString(data['preview']) ?? '',
            isError: asBool(data['isError']) ?? false,
          ),
        );
        _changed();
      case 'message':
        final json = asMap(data['message']);
        if (json == null) return;
        final ChatMessage message;
        try {
          message = ChatMessage.fromJson(json);
        } on Object {
          return;
        }
        _written
          ..removeWhere((m) => m.id == message.id)
          ..add(message);
        _leaf = message.id;
        if (message.id == _partialId) _clearPartial();
        if (message.id == _resultsId) {
          _resultsId = null;
          _results.clear();
        }
        _changed();
      case 'run':
        final before = (_run.status, _run.activity, _run.activeTool);
        _setRun(data['run']);
        if (before == (_run.status, _run.activity, _run.activeTool)) return;
        _changed();
      case 'end':
        _setRun(data['run']);
        _clearPartial();
        ended = true;
        _changed();
      default:
        return;
    }
    _emit();
  }

  @override
  void dispose() {
    _disposed = true;
    if (!_stop.isCompleted) _stop.complete();
    super.dispose();
  }
}
