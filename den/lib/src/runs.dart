import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';

import 'api.dart';
import 'chat_stream.dart';
import 'events.dart';
import 'gateway.dart';
import 'run_history.dart';
import 'run_tools.dart';
import 'settings.dart';
import 'store.dart';

/// Records written by runs carry this device id, so every device pulls
/// them, including the one that started the run.
const runDeviceId = 'den';

/// The id the app gives the Den's gateway provider; run messages use it so
/// the app shows them as the Den's.
const denProviderId = 'tako-den';

/// Finished runs are kept this long.
const runRetention = Duration(days: 30);

/// Queued runs one user may have waiting.
const maxQueuedPerUser = 20;

const _stepLimitHint =
    'You have used every tool step allowed for this reply. Answer now with '
    'what you have found, and say what is left to do.';

final class _ConversationGone implements Exception {
  const _ConversationGone();
}

/// One model response: the message written for it and the tools it asked
/// for.
typedef _Answer = ({
  Map<String, Object?> message,
  List<ModelToolCall> calls,
  ({String code, String message})? failure,
});

/// A queued or running run and everything its live viewers need.
final class _RunTask {
  _RunTask(this.user, this.run, this.request);
  User user;
  final Map<String, Object?> run;

  /// The options it was created with: tools, connectors, generateTitle.
  final Map<String, Object?> request;
  final abort = Completer<void>();
  final done = Completer<void>();
  final subscribers = <StreamController<List<int>>>{};
  bool shutdown = false;

  bool get cancelled => abort.isCompleted;
  String get id => run['id'] as String;
  String get status => run['status'] as String;

  // The message being streamed, for viewers that connect late.
  String? partialId;
  final partialText = StringBuffer();
  final partialReasoning = StringBuffer();
  final partialCalls = <Map<String, Object?>>[];

  // Text not yet sent to viewers; sent at most every 40 ms.
  final _pendingText = StringBuffer();
  final _pendingReasoning = StringBuffer();
  Timer? _flushTimer;

  Map<String, Object?>? get partial => partialId == null
      ? null
      : {
          'id': partialId,
          'role': 'assistant',
          'content': [
            if (partialReasoning.isNotEmpty)
              {'type': 'reasoning', 'text': partialReasoning.toString()},
            if (partialText.isNotEmpty)
              {'type': 'text', 'text': partialText.toString()},
            ...partialCalls,
          ],
        };

  void startPartial(String id) {
    flush();
    partialId = id;
    partialText.clear();
    partialReasoning.clear();
    partialCalls.clear();
  }

  void endPartial() {
    flush();
    partialId = null;
    partialText.clear();
    partialReasoning.clear();
    partialCalls.clear();
  }

  void addDelta({String text = '', String reasoning = ''}) {
    partialText.write(text);
    partialReasoning.write(reasoning);
    _pendingText.write(text);
    _pendingReasoning.write(reasoning);
    _flushTimer ??= Timer(const Duration(milliseconds: 40), flush);
  }

  void flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_pendingText.isEmpty && _pendingReasoning.isEmpty) return;
    final data = {
      'messageId': partialId,
      if (_pendingText.isNotEmpty) 'text': _pendingText.toString(),
      if (_pendingReasoning.isNotEmpty)
        'reasoning': _pendingReasoning.toString(),
    };
    _pendingText.clear();
    _pendingReasoning.clear();
    _send('delta', data);
  }

  /// Sends an event to live viewers, after any text still pending.
  void send(String event, Object data) {
    flush();
    _send(event, data);
  }

  void _send(String event, Object data) {
    final bytes = utf8.encode('event: $event\ndata: ${jsonEncode(data)}\n\n');
    for (final subscriber in subscribers.toList()) {
      if (!subscriber.isClosed) subscriber.add(bytes);
    }
  }
}

/// Runs chats on the server: a queue with per-user and total limits, the
/// model and tool loop, and live progress for viewers.
final class RunManager {
  RunManager({
    required this.store,
    required this.gateway,
    required this.settings,
    required this.events,
    required this.tools,
  });

  final Store store;
  final Gateway gateway;
  final Settings settings;
  final EventHub events;
  final RunToolsFactory tools;

  /// Queued and running runs, in the order they were created.
  final _tasks = <String, _RunTask>{};
  bool _closing = false;

  /// Prunes old runs, marks runs that were running when the server stopped
  /// as interrupted, and starts the queued ones again.
  void recover() {
    final cutoff = now() - runRetention.inMilliseconds;
    store.db.execute(
      "DELETE FROM runs WHERE status NOT IN ('queued', 'running') AND updated_at < ?",
      [cutoff],
    );
    for (final row in store.db.select(
      "SELECT * FROM runs WHERE status IN ('queued', 'running') ORDER BY created_at",
    )) {
      final data = jsonDecode(row['data'] as String) as Map<String, Object?>;
      final user = store.userById(row['user_id'] as String);
      if (user == null) continue;
      if (row['status'] == 'running') {
        _store({
          ...data,
          'status': 'error',
          'error': {
            'code': 'interrupted',
            'message': 'The server restarted while this run was going.',
          },
          'activity': null,
          'activeTool': null,
          'finishedAt': iso(now()),
          'updatedAt': iso(now()),
        }, user.id);
        continue;
      }
      final request = (data.remove('_request') as Map?)
          ?.cast<String, Object?>();
      _tasks[data['id'] as String] = _RunTask(user, data, request ?? {});
    }
    _schedule();
  }

  /// Routes under `/v1/runs`, or null for other paths.
  Future<Response?> route(Request request, User user) async {
    final parts = request.url.pathSegments;
    if (parts.length < 2 || parts[1] != 'runs' || parts.length > 4) {
      return null;
    }
    final method = request.method;
    final id = parts.length > 2 ? parts[2] : null;
    if (id == null) {
      if (method == 'POST') {
        return json(await create(user, await body(request)), status: 202);
      }
      if (method == 'GET') {
        final query = request.url.queryParameters;
        final limit = int.tryParse(query['limit'] ?? '50');
        if (limit == null || limit < 1 || limit > 200) {
          fail(400, 'invalid_request');
        }
        return json({
          'runs': list(
            user,
            active: query['active'] == '1' || query['active'] == 'true',
            conversationId: query['conversationId'],
            limit: limit,
          ),
        });
      }
      return null;
    }
    if (parts.length == 3 && method == 'GET') return json(get(user, id));
    if (parts.length == 4 && parts[3] == 'stop' && method == 'POST') {
      return json(await stop(user, id));
    }
    if (parts.length == 4 && parts[3] == 'events' && method == 'GET') {
      return Response.ok(
        subscribe(user, id),
        headers: {
          'content-type': 'text/event-stream',
          'cache-control': 'no-cache',
        },
        context: {'shelf.io.buffer_output': false},
      );
    }
    return null;
  }

  Future<Map<String, Object?>> create(
    User user,
    Map<String, Object?> body,
  ) async {
    if (user.permissions['cloudRuns'] != true) fail(403, 'forbidden');
    if (settings.runs['enabled'] != true) fail(403, 'runs_disabled');
    final conversationId = string(body, 'conversationId', max: 128);
    final conversation = store.record(user, 'conversations', conversationId);
    final data = conversation?.data;
    if (conversation == null || conversation.deleted || data is! Map) {
      fail(404, 'not_found');
    }
    final parentId = body['parentId'] != null
        ? string(body, 'parentId', max: 128)
        : data['activeLeafId'];
    if (parentId is! String) fail(404, 'not_found');
    final parent = store.record(user, 'messages', parentId);
    if (parent == null ||
        parent.deleted ||
        (parent.data as Map?)?['conversationId'] != conversationId) {
      fail(404, 'not_found');
    }
    final model = body['model'] != null
        ? string(body, 'model', max: 512)
        : data['model'];
    if (model is! String || gateway.providerFor(user, model) == null) {
      fail(404, 'model_not_found');
    }
    final toolsOn = boolean(body, 'tools');
    final connectors = body['connectors'] == null
        ? null
        : body['connectors'] is List && (body['connectors'] as List).isEmpty
        ? <String>[]
        : strings(body['connectors']);
    final generateTitle = boolean(body, 'generateTitle', fallback: false);
    final mine = _tasks.values.where((t) => t.user.id == user.id);
    if (mine.any((t) => t.run['conversationId'] == conversationId)) {
      fail(409, 'run_active');
    }
    if (mine.where((t) => t.status == 'queued').length >= maxQueuedPerUser) {
      fail(429, 'too_many_runs');
    }
    final at = iso(now());
    final run = <String, Object?>{
      'id': newId(),
      'conversationId': conversationId,
      'parentId': parentId,
      'model': model,
      'status': 'queued',
      'error': null,
      'title': data['title'] is String ? data['title'] : '',
      'tools': <String>[],
      'connectors': <String>[],
      'messageIds': <String>[],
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
    };
    final task = _RunTask(user, run, {
      'tools': toolsOn,
      'connectors': connectors,
      'generateTitle': generateTitle,
    });
    _tasks[task.id] = task;
    _save(task);
    _publish(task);
    _schedule();
    return _public(run);
  }

  List<Map<String, Object?>> list(
    User user, {
    bool active = false,
    String? conversationId,
    int limit = 50,
  }) {
    final rows = store.db.select(
      '''
      SELECT data FROM runs WHERE user_id = ?
      ${active ? "AND status IN ('queued', 'running')" : ''}
      ${conversationId == null ? '' : 'AND conversation_id = ?'}
      ORDER BY created_at DESC, id DESC LIMIT ?
      ''',
      [user.id, ?conversationId, limit],
    );
    return [
      for (final row in rows)
        _public(
          _liveRun(jsonDecode(row['data'] as String) as Map<String, Object?>),
        ),
    ];
  }

  Map<String, Object?> get(User user, String id) => _public(_find(user, id));

  /// The newest state: the task's while it is queued or running.
  Map<String, Object?> _liveRun(Map<String, Object?> stored) =>
      _tasks[stored['id']]?.run ?? stored;

  Map<String, Object?> _find(User user, String id) {
    final task = _tasks[id];
    if (task != null && task.user.id == user.id) return task.run;
    final rows = store.db.select(
      'SELECT data FROM runs WHERE id = ? AND user_id = ?',
      [id, user.id],
    );
    if (rows.isEmpty) fail(404, 'not_found');
    return jsonDecode(rows.first['data'] as String) as Map<String, Object?>;
  }

  Future<Map<String, Object?>> stop(User user, String id) async {
    final run = _find(user, id);
    final task = _tasks[id];
    if (task == null) return _public(run);
    if (task.status == 'queued') {
      _finish(task, 'stopped');
      return _public(task.run);
    }
    if (!task.abort.isCompleted) task.abort.complete();
    // Usually quick: the stream is aborted and the partial message written.
    await task.done.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {},
    );
    return _public(task.run);
  }

  Stream<List<int>> subscribe(User user, String id) {
    final run = _find(user, id);
    final task = _tasks[id];
    List<int> event(String name, Object data) =>
        utf8.encode('event: $name\ndata: ${jsonEncode(data)}\n\n');
    if (task == null) {
      return Stream.fromIterable([
        event('snapshot', {'run': _public(run), 'partial': null}),
        event('end', {'run': _public(run)}),
      ]);
    }
    late final StreamController<List<int>> out;
    Timer? keepAlive;
    out = StreamController<List<int>>(
      onListen: () {
        task.flush();
        out.add(
          event('snapshot', {
            'run': _public(task.run),
            'partial': task.partial,
          }),
        );
        task.subscribers.add(out);
        keepAlive = Timer.periodic(
          const Duration(seconds: 25),
          (_) => out.add(utf8.encode(': ping\n\n')),
        );
      },
      onCancel: () {
        keepAlive?.cancel();
        task.subscribers.remove(out);
      },
    );
    return out.stream;
  }

  /// Stops every run. Running ones are marked interrupted; queued ones stay
  /// queued and start again after a restart.
  Future<void> close() async {
    _closing = true;
    final running = _tasks.values.where((t) => t.status == 'running').toList();
    for (final task in running) {
      task.shutdown = true;
      if (!task.abort.isCompleted) task.abort.complete();
    }
    await Future.wait([
      for (final task in running)
        task.done.future.timeout(const Duration(seconds: 5), onTimeout: () {}),
    ]);
    for (final task in _tasks.values) {
      for (final subscriber in task.subscribers.toList()) {
        await subscriber.close();
      }
    }
    _tasks.clear();
  }

  void _schedule() {
    if (_closing) return;
    final limits = settings.runs;
    final maxTotal = limits['maxTotal'] as int;
    final maxPerUser = limits['maxPerUser'] as int;
    var running = _tasks.values.where((t) => t.status == 'running').length;
    for (final task in _tasks.values.toList()) {
      if (running >= maxTotal) return;
      if (task.status != 'queued') continue;
      final mine = _tasks.values
          .where((t) => t.user.id == task.user.id && t.status == 'running')
          .length;
      if (mine >= maxPerUser) continue;
      task.run['status'] = 'running';
      task.run['startedAt'] = iso(now());
      running++;
      unawaited(_execute(task));
    }
  }

  Future<void> _execute(_RunTask task) async {
    final run = task.run;
    var status = 'done';
    ({String code, String message})? failure;
    try {
      final user = store.userById(task.user.id);
      if (user == null || user.disabled) {
        status = 'stopped';
        return;
      }
      task.user = user;
      final conversation = _conversation(task);
      final connectorIds = task.request['connectors'];
      final toolset = await tools(
        user,
        enabled: task.request['tools'] != false,
        connectorIds: connectorIds is List ? connectorIds.cast<String>() : null,
      );
      run['tools'] = [for (final tool in toolset.tools) tool.modelName];
      run['connectors'] = toolset.connectorIds;
      run['activity'] = 'thinking';
      _changed(task);

      final parent = store.record(user, 'messages', run['parentId'] as String);
      final offset =
          ((parent?.data as Map?)?['timezoneOffsetMinutes'] as num?)?.toInt() ??
          0;
      var leaf = run['parentId'] as String;
      final maxSteps = settings.runs['maxSteps'] as int;
      final conversationId = run['conversationId'] as String;
      var current = conversation;
      for (var step = 1; ; step++) {
        if (task.cancelled) {
          status = 'stopped';
          break;
        }
        final last = step > maxSteps;
        run['steps'] = step;
        final messages = [
          {
            'role': 'system',
            'content': _systemPrompt(current, toolset, offset, last: last),
          },
          ...historyMessages(messagePath(store, user, conversationId, leaf)),
        ];
        final answer = await _respond(
          task,
          messages,
          last || toolset.tools.isEmpty ? const [] : toolset.definitions,
          parentId: leaf,
          offset: offset,
        );
        _write(task, answer.message);
        leaf = answer.message['id'] as String;
        if (answer.failure != null) {
          status = 'error';
          failure = answer.failure;
          break;
        }
        if (task.cancelled) {
          status = 'stopped';
          break;
        }
        if (answer.calls.isEmpty) break;
        final results = await _runTools(task, toolset, answer.calls, leaf);
        _write(task, {
          'id': results.id,
          'conversationId': conversationId,
          'parentId': leaf,
          'role': 'tool',
          'content': results.blocks,
          'createdAt': iso(now()),
          'timezoneOffsetMinutes': offset,
          'providerId': denProviderId,
          'model': run['model'],
          'status': 'done',
          'contextEnvelope': null,
        });
        leaf = results.id;
        current = _conversation(task);
      }
      if (status == 'done' && task.request['generateTitle'] == true) {
        await _generateTitle(task, leaf);
      }
    } on _ConversationGone {
      status = 'error';
      failure = (
        code: 'conversation_deleted',
        message: 'The conversation was deleted.',
      );
    } on Object {
      status = task.cancelled ? 'stopped' : 'error';
      if (!task.cancelled) {
        failure = (code: 'internal_error', message: 'Something went wrong.');
      }
    } finally {
      if (task.shutdown) {
        status = 'error';
        failure = (
          code: 'interrupted',
          message: 'The server stopped while this run was going.',
        );
      }
      _finish(task, status, failure);
    }
  }

  Map<String, Object?> _conversation(_RunTask task) {
    final record = store.record(
      task.user,
      'conversations',
      task.run['conversationId'] as String,
    );
    final data = record?.data;
    if (record == null || record.deleted || data is! Map) {
      throw const _ConversationGone();
    }
    return data.cast<String, Object?>();
  }

  String _systemPrompt(
    Map<String, Object?> conversation,
    RunToolset toolset,
    int offset, {
    required bool last,
  }) {
    final base = conversation['systemPrompt'];
    final local = DateTime.now().toUtc().add(Duration(minutes: offset));
    String two(int n) => n.toString().padLeft(2, '0');
    final zone =
        '${offset < 0 ? '-' : '+'}${two(offset.abs() ~/ 60)}:${two(offset.abs() % 60)}';
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final note = StringBuffer()
      ..writeln(
        'This reply is being written on the Tako Den server '
        '"${settings.data['serverName']}", not in the Tako app on the '
        "user's phone, so the phone's tools (screen, apps, files, "
        'notifications, memory) are not available. Use only the tools in '
        'this request; when a task needs the phone, say so.',
      )
      ..writeln(
        'Current time for the user: ${local.year}-${two(local.month)}-'
        '${two(local.day)} ${days[local.weekday - 1]} ${two(local.hour)}:'
        '${two(local.minute)} (UTC$zone).',
      );
    for (final instructions in toolset.notes) {
      note.writeln(instructions);
    }
    if (last) note.writeln(_stepLimitHint);
    final prompt = base is String && base.trim().isNotEmpty ? '$base\n\n' : '';
    return '$prompt---\n${note.toString().trim()}';
  }

  /// Streams one model response for [task] and builds its message.
  Future<_Answer> _respond(
    _RunTask task,
    List<Map<String, Object?>> messages,
    List<Map<String, Object?>> definitions, {
    required String parentId,
    required int offset,
  }) async {
    final run = task.run;
    final id = newId();
    final startedAt = iso(now());
    final clock = Stopwatch()..start();
    task.startPartial(id);
    _activity(task, 'thinking');
    final response = ModelResponse();
    int? reasoningMs;
    ({String code, String message})? failure;
    try {
      final chat = await gateway.openChat(task.user, {
        'model': run['model'],
        'messages': messages,
        'stream': true,
        'stream_options': {'include_usage': true},
        if (definitions.isNotEmpty) 'tools': definitions,
      }, abort: task.abort.future);
      final chunks = chatChunks(
        _until(chat.stream, task.abort.future),
        sse: chat.contentType.contains('event-stream'),
      );
      await for (final chunk in chunks) {
        final added = response.add(chunk);
        if (added.reasoning.isNotEmpty) {
          task.addDelta(reasoning: added.reasoning);
        }
        if (added.text.isNotEmpty) {
          reasoningMs ??= clock.elapsedMilliseconds;
          if (run['activity'] != 'writing') _activity(task, 'writing');
          task.addDelta(text: added.text);
        }
        if (added.newCalls.isNotEmpty && run['activity'] != 'writing') {
          _activity(task, 'writing');
        }
        if (response.error != null) break;
      }
    } on GatewayFailure catch (e) {
      if (!task.cancelled) failure = (code: e.code, message: e.message);
    } on ApiException catch (e) {
      failure = (
        code: e.code,
        message: switch (e.code) {
          'model_not_found' => 'This model is not available to you.',
          'quota_exceeded' => "Today's limit for shared models is reached.",
          _ => 'The request was refused (${e.code}).',
        },
      );
    } on Object {
      if (!task.cancelled) {
        failure = (
          code: 'upstream_unreachable',
          message: 'The connection to the model provider broke.',
        );
      }
    }
    if (failure == null && response.error != null) {
      failure = (code: 'upstream_error', message: _cut(response.error!, 500));
    }
    final text = response.text;
    var calls = definitions.isEmpty ? <ModelToolCall>[] : response.toolCalls;
    if (task.cancelled) calls = const [];
    if (failure == null &&
        !task.cancelled &&
        text.trim().isEmpty &&
        calls.isEmpty) {
      failure = (
        code: 'empty_response',
        message: 'The model returned an empty answer.',
      );
    }
    if (failure != null) calls = const [];
    final usage = {
      if (response.inputTokens != null) 'inputTokens': response.inputTokens,
      if (response.outputTokens != null) 'outputTokens': response.outputTokens,
      if (response.inputTokens != null && response.outputTokens != null)
        'totalTokens': response.inputTokens! + response.outputTokens!,
    };
    final totals = run['usage'] as Map;
    totals['inputTokens'] =
        (totals['inputTokens'] as int) + (response.inputTokens ?? 0);
    totals['outputTokens'] =
        (totals['outputTokens'] as int) + (response.outputTokens ?? 0);
    final message = <String, Object?>{
      'id': id,
      'conversationId': run['conversationId'],
      'parentId': parentId,
      'role': 'assistant',
      'content': [
        if (response.reasoning.isNotEmpty)
          {
            'type': 'reasoning',
            'text': response.reasoning,
            'durationMs': reasoningMs ?? clock.elapsedMilliseconds,
            'api': 'chatCompletions',
          },
        if (text.isNotEmpty) {'type': 'text', 'text': text},
        for (final call in calls)
          {
            'type': 'toolCall',
            'id': call.id,
            'name': call.name,
            'arguments': call.arguments,
          },
      ],
      'createdAt': startedAt,
      'timezoneOffsetMinutes': offset,
      'providerId': denProviderId,
      'model': run['model'],
      'status': task.cancelled
          ? 'stopped'
          : failure != null
          ? 'error'
          : 'done',
      'contextEnvelope': null,
      if (usage.isNotEmpty) 'usage': usage,
      if (failure != null) 'error': failure.message,
    };
    for (final call in calls) {
      task.send('tool_call', {
        'messageId': id,
        'id': call.id,
        'name': call.name,
        'arguments': call.arguments,
      });
    }
    task.endPartial();
    return (message: message, calls: calls, failure: failure);
  }

  Future<({String id, List<Map<String, Object?>> blocks})> _runTools(
    _RunTask task,
    RunToolset toolset,
    List<ModelToolCall> calls,
    String assistantId,
  ) async {
    final id = newId();
    final blocks = <Map<String, Object?>>[];
    for (final call in calls) {
      ToolOutcome outcome;
      if (task.cancelled) {
        // Every call keeps a result, so the history stays valid.
        outcome = (text: '{"error":"stopped"}', isError: true);
      } else {
        task.run['activeTool'] = call.name;
        _activity(task, 'tool');
        final tool = toolset.named(call.name);
        Object? arguments;
        try {
          arguments = jsonDecode(
            call.arguments.isEmpty ? '{}' : call.arguments,
          );
        } on FormatException {
          arguments = null;
        }
        if (tool == null) {
          outcome = (
            text: jsonEncode({
              'error': 'unknown_tool',
              'message': 'There is no tool named ${call.name} here.',
            }),
            isError: true,
          );
        } else if (arguments is! Map<String, Object?>) {
          outcome = (
            text:
                '{"error":"invalid_arguments","message":"Arguments must be a JSON object."}',
            isError: true,
          );
        } else {
          try {
            outcome = await tool
                .call(arguments, task.abort.future)
                .timeout(const Duration(minutes: 5));
          } on TimeoutException {
            outcome = (text: '{"error":"timeout"}', isError: true);
          } on Object {
            outcome = (text: '{"error":"tool_failed"}', isError: true);
          }
        }
        task.run['toolCalls'] = (task.run['toolCalls'] as int) + 1;
        task.run['activeTool'] = null;
      }
      final text = clipToolText(outcome.text);
      blocks.add({
        'type': 'toolResult',
        'toolCallId': call.id,
        'toolName': call.name,
        'content': text,
        if (outcome.isError) 'isError': true,
      });
      task.send('tool_result', {
        'messageId': id,
        'toolCallId': call.id,
        'name': call.name,
        'isError': outcome.isError,
        'preview': _cut(text, 2000),
      });
    }
    if (!task.cancelled) _activity(task, 'thinking');
    return (id: id, blocks: blocks);
  }

  /// Writes [message] and moves the conversation to it, in one sync change.
  void _write(_RunTask task, Map<String, Object?> message) {
    final user = task.user;
    final conversationId = task.run['conversationId'] as String;
    final current = store.record(user, 'conversations', conversationId);
    final data = current?.data;
    if (current == null || current.deleted || data is! Map) {
      throw const _ConversationGone();
    }
    _fit(message);
    final id = message['id'] as String;
    final results = store.push(Device(runDeviceId, user, 'Tako Den'), [
      SyncChange(
        collection: 'messages',
        id: id,
        baseVersion: store.record(user, 'messages', id)?.version ?? 0,
        data: message,
      ),
      SyncChange(
        collection: 'conversations',
        id: conversationId,
        baseVersion: current.version,
        data: {...data, 'activeLeafId': id, 'updatedAt': iso(now())},
      ),
    ]);
    if (results.first is! PushApplied) {
      throw StateError('The message was not stored.');
    }
    events.publish(user.id, 'sync', {
      'seq': store.currentSeq(user),
      'deviceId': runDeviceId,
    });
    (task.run['messageIds'] as List).add(id);
    task.run['leafId'] = id;
    task.send('message', {'message': message});
    _changed(task);
  }

  /// Keeps a message under the sync size limit by cutting its longest text.
  static void _fit(Map<String, Object?> message) {
    const budget = maxRecordBytes - 16 * 1024;
    for (var round = 0; round < 12; round++) {
      final size = utf8.encode(jsonEncode(message)).length;
      if (size <= budget) return;
      Map<String, Object?>? longest;
      var length = 0;
      for (final block in message['content'] as List) {
        final map = block as Map<String, Object?>;
        final key = map['type'] == 'toolResult' ? 'content' : 'text';
        final value = map[key];
        if (value is String && value.length > length) {
          longest = map;
          length = value.length;
        }
      }
      if (longest == null || length < 100) return;
      final key = longest['type'] == 'toolResult' ? 'content' : 'text';
      final value = longest[key] as String;
      longest[key] =
          '${value.substring(0, value.length ~/ 2)}\n[… cut to fit the sync limit]';
    }
  }

  Future<void> _generateTitle(_RunTask task, String leaf) async {
    try {
      final user = task.user;
      final conversationId = task.run['conversationId'] as String;
      final path = messagePath(store, user, conversationId, leaf);
      final question = path
          .where((m) => m['role'] == 'user')
          .map(messageText)
          .firstWhere((t) => t.trim().isNotEmpty, orElse: () => '');
      final answer = path.reversed
          .where((m) => m['role'] == 'assistant')
          .map(messageText)
          .firstWhere((t) => t.trim().isNotEmpty, orElse: () => '');
      if (question.isEmpty) return;
      final chat = await gateway
          .openChat(user, {
            'model': task.run['model'],
            'messages': [
              {
                'role': 'system',
                'content':
                    'Write a title of at most six words for this '
                    "conversation, in the language of the user's message. "
                    'Reply with the title only: no quotes and no full stop.',
              },
              {
                'role': 'user',
                'content':
                    'User: ${_cut(question, 1500)}\n\nAssistant: ${_cut(answer, 1500)}',
              },
            ],
            'max_tokens': 400,
            'stream': false,
          }, abort: task.abort.future)
          .timeout(const Duration(seconds: 60));
      final response = ModelResponse();
      await for (final chunk in chatChunks(
        chat.stream,
        sse: chat.contentType.contains('event-stream'),
      ).timeout(const Duration(seconds: 60))) {
        response.add(chunk);
      }
      var title = response.text
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty, orElse: () => '')
          .replaceAll(RegExp(r'^[#*\s"“「『]+|["”」』*\s.。]+$'), '');
      if (title.isEmpty) return;
      if (title.length > 80) title = title.substring(0, 80);
      final current = store.record(user, 'conversations', conversationId);
      final data = current?.data;
      if (current == null || current.deleted || data is! Map) return;
      store.push(Device(runDeviceId, user, 'Tako Den'), [
        SyncChange(
          collection: 'conversations',
          id: conversationId,
          baseVersion: current.version,
          data: {...data, 'title': title},
        ),
      ]);
      task.run['title'] = title;
      events.publish(user.id, 'sync', {
        'seq': store.currentSeq(user),
        'deviceId': runDeviceId,
      });
    } on Object {
      // The answer is what matters; the title can stay as it was.
    }
  }

  void _activity(_RunTask task, String? activity) {
    if (task.run['activity'] == activity) return;
    task.run['activity'] = activity;
    _publish(task);
  }

  void _finish(
    _RunTask task,
    String status, [
    ({String code, String message})? failure,
  ]) {
    final run = task.run;
    task.endPartial();
    run['status'] = status;
    run['error'] = failure == null
        ? null
        : {'code': failure.code, 'message': failure.message};
    run['activity'] = null;
    run['activeTool'] = null;
    run['finishedAt'] = iso(now());
    _changed(task);
    task.send('end', {'run': _public(run)});
    for (final subscriber in task.subscribers.toList()) {
      unawaited(subscriber.close());
    }
    task.subscribers.clear();
    _tasks.remove(task.id);
    if (!task.done.isCompleted) task.done.complete();
    _schedule();
  }

  /// Saves and announces a change of [task].
  void _changed(_RunTask task) {
    _save(task);
    _publish(task);
  }

  void _publish(_RunTask task) {
    final run = _public(task.run);
    events.publish(task.user.id, 'run', {'run': run});
    task.send('run', {'run': run});
  }

  void _save(_RunTask task) {
    task.run['updatedAt'] = iso(now());
    _store({...task.run, '_request': task.request}, task.user.id);
  }

  void _store(Map<String, Object?> run, String userId) {
    store.db.execute(
      '''
      INSERT INTO runs (id, user_id, conversation_id, status, data, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET status = excluded.status,
        data = excluded.data, updated_at = excluded.updated_at
      ''',
      [
        run['id'],
        userId,
        run['conversationId'],
        run['status'],
        jsonEncode(run),
        DateTime.parse(run['createdAt'] as String).millisecondsSinceEpoch,
        now(),
      ],
    );
  }

  static Map<String, Object?> _public(Map<String, Object?> run) => {
    for (final entry in run.entries)
      if (!entry.key.startsWith('_')) entry.key: entry.value,
  };
}

/// [source] until [stop] completes, then done: a stop ends reading even when
/// the HTTP client cannot abort the response.
Stream<T> _until<T>(Stream<T> source, Future<void> stop) {
  late final StreamController<T> out;
  StreamSubscription<T>? subscription;
  out = StreamController<T>(
    onListen: () {
      subscription = source.listen(
        out.add,
        onError: out.addError,
        onDone: out.close,
      );
      unawaited(
        stop.then((_) {
          // Close first: cancelling a source that waits on a silent
          // connection may not finish until the connection does.
          if (!out.isClosed) unawaited(out.close());
          unawaited(subscription?.cancel());
        }),
      );
    },
    onPause: () => subscription?.pause(),
    onResume: () => subscription?.resume(),
    // Not awaited, for the same reason.
    onCancel: () {
      unawaited(subscription?.cancel());
    },
  );
  return out.stream;
}

String _cut(String value, int length) =>
    value.length <= length ? value : '${value.substring(0, length)}…';
