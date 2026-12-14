import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Versions that need no `initialize`, newest first.
const mcpModernVersions = ['2026-07-28'];

/// Versions negotiated through `initialize`, newest first.
const mcpLegacyVersions = ['2025-11-25', '2025-06-18', '2025-03-26'];

/// A failure talking to an MCP server or its authorization server.
final class McpException implements Exception {
  const McpException(
    this.code,
    this.message, {
    this.status,
    this.wwwAuthenticate,
  });

  /// unauthorized | forbidden | unreachable | http_error | protocol_error |
  /// rpc_error | timeout | too_large | input_required | unsupported_version |
  /// cancelled | oauth_unsupported | oauth_failed
  final String code;

  /// For people; never carries tokens, header values or response bodies.
  final String message;
  final int? status;

  /// The challenge of a 401 or 403, for OAuth discovery and step-up.
  final String? wwwAuthenticate;

  @override
  String toString() => message;
}

const _emptySchema = <String, Object?>{
  'type': 'object',
  'properties': <String, Object?>{},
};

/// A tool as its server describes it. Annotations are untrusted hints.
final class McpTool {
  const McpTool({
    required this.name,
    this.title,
    this.description = '',
    this.inputSchema = _emptySchema,
    this.annotations = const {},
  });

  /// A missing or non-object schema becomes an empty object schema, so every
  /// tool can still be offered to a model.
  factory McpTool.fromJson(Map<String, Object?> json) {
    final name = json['name'];
    if (name is! String || name.isEmpty) {
      throw const FormatException('An MCP tool needs a name.');
    }
    return McpTool(
      name: name,
      title: _text(json['title']),
      description: switch (json['description']) {
        final String text => text,
        _ => '',
      },
      inputSchema: switch (json['inputSchema']) {
        final Map<String, Object?> schema => schema,
        _ => _emptySchema,
      },
      annotations: switch (json['annotations']) {
        final Map<String, Object?> value => value,
        _ => const <String, Object?>{},
      },
    );
  }

  final String name;
  final String? title;
  final String description;
  final Map<String, Object?> inputSchema;
  final Map<String, Object?> annotations;

  bool get readOnly => annotations['readOnlyHint'] == true;

  Map<String, Object?> toJson() => {
    'name': name,
    'title': ?title,
    'description': description,
    'inputSchema': inputSchema,
    'annotations': annotations,
  };
}

/// What a tool returned. A failed tool ([isError]) is still a result: the
/// model should see the failure and may try differently.
final class McpCallResult {
  const McpCallResult({
    this.content = const [],
    this.structuredContent,
    this.isError = false,
  });

  factory McpCallResult.fromJson(Map<String, Object?> json) => McpCallResult(
    content: [
      if (json['content'] case final List items)
        for (final item in items)
          if (item is Map<String, Object?>) item,
    ],
    structuredContent: json['structuredContent'],
    isError: json['isError'] == true,
  );

  final List<Map<String, Object?>> content;
  final Object? structuredContent;
  final bool isError;

  /// The result as text for a language model: text items joined by blank
  /// lines; image/audio as `[image: image/png]`; resource_link as
  /// `[link: name <uri>]`; an embedded text resource as its uri line plus its
  /// text; an embedded blob as `[file: uri]`; structuredContent as JSON when
  /// there is no text item; `(no output)` when empty.
  String get text {
    final parts = <String>[];
    var hasText = false;
    for (final item in content) {
      final type = item['type'];
      switch (type) {
        case 'text':
          hasText = true;
          if (item['text'] case final String value) parts.add(value);
        case 'image' || 'audio':
          parts.add(switch (item['mimeType']) {
            final String mime when mime.isNotEmpty => '[$type: $mime]',
            _ => '[$type]',
          });
        case 'resource_link':
          final uri = item['uri'];
          parts.add(switch (item['name']) {
            final String name when name.isNotEmpty => '[link: $name <$uri>]',
            _ => '[link: <$uri>]',
          });
        case 'resource':
          if (item['resource'] case final Map resource) {
            final uri = resource['uri'];
            if (resource['text'] case final String value) {
              parts.add('$uri\n$value');
            } else if (resource['blob'] != null) {
              parts.add('[file: $uri]');
            }
          }
      }
    }
    if (!hasText && structuredContent != null) {
      parts.add(jsonEncode(structuredContent));
    }
    return parts.isEmpty ? '(no output)' : parts.join('\n\n');
  }

  Map<String, Object?> toJson() => {
    'content': content,
    'structuredContent': ?structuredContent,
    'isError': isError,
    'text': text,
  };
}

/// What [McpClient.connect] learned about the server.
final class McpServerInfo {
  const McpServerInfo({
    required this.protocolVersion,
    required this.modern,
    this.name,
    this.version,
    this.instructions,
  });

  final String protocolVersion;

  /// A stateless server of the `server/discover` era rather than one with
  /// `initialize` and sessions.
  final bool modern;
  final String? name;
  final String? version;

  /// Guidance the server wants a model to read.
  final String? instructions;

  Map<String, Object?> toJson() => {
    'protocolVersion': protocolVersion,
    'modern': modern,
    'name': ?name,
    'version': ?version,
    'instructions': ?instructions,
  };
}

/// Called before every HTTP request, so a caller can refresh a token between
/// requests of one long run.
typedef McpHeaders = Future<Map<String, String>> Function();

const _unreachable = McpException(
  'unreachable',
  'The MCP server could not be reached.',
);
const _invalid = McpException(
  'protocol_error',
  'The MCP server sent an answer that is not valid MCP.',
);
const _tooLarge = McpException(
  'too_large',
  'The MCP server sent more data than this client accepts.',
);
const _timedOut = McpException(
  'timeout',
  'The MCP server did not answer in time.',
);
const _cancelled = McpException('cancelled', 'The request was cancelled.');
const _inputRequired = McpException(
  'input_required',
  'The tool asked for input that a background run cannot give.',
);

/// Bodies of errors and acknowledgements only need to be recognized.
const _smallBody = 64 * 1024;
const _maxPages = 50;
const _maxTools = 1000;
const _maxInputRounds = 20;

/// A Streamable HTTP client for one MCP server. It speaks the stateless
/// modern protocol, or the session-based legacy one when the server is older.
final class McpClient {
  McpClient(
    this.url, {
    required http.Client client,
    McpHeaders? headers,
    this.timeout = const Duration(seconds: 30),
    this.callTimeout = const Duration(minutes: 2),
    this.maxResponseBytes = 8 * 1024 * 1024,
    this.clientName = 'Tako Den',
    this.clientVersion = '0.3.0',
  }) : _client = client,
       _headers = headers;

  final Uri url;
  final Duration timeout;
  final Duration callTimeout;
  final int maxResponseBytes;
  final String clientName;
  final String clientVersion;
  final http.Client _client;
  final McpHeaders? _headers;

  var _nextId = 1;
  McpServerInfo? _info;
  Future<McpServerInfo>? _connecting;
  String? _sessionId;

  /// `x-mcp-header` arguments per tool, learned from the last tool list.
  var _toolHeaders = <String, List<_ParamHeader>>{};

  /// Detects the era and version once; later calls reuse it. Concurrent
  /// callers share one attempt, and a failed attempt is not remembered.
  Future<McpServerInfo> connect() async {
    if (_info case final info?) return info;
    final attempt = _connecting ??= _detect();
    try {
      return _info = await attempt;
    } finally {
      if (identical(_connecting, attempt)) _connecting = null;
    }
  }

  /// Every tool, following `nextCursor` up to 50 pages or 1000 tools. On the
  /// modern protocol, tools whose `x-mcp-header` annotations break the spec
  /// are left out, as the spec requires.
  Future<List<McpTool>> listTools() async {
    final tools = <McpTool>[];
    final names = <String>{};
    final headers = <String, List<_ParamHeader>>{};
    final cursors = <String>{};
    String? cursor;
    for (var page = 0; page < _maxPages && tools.length < _maxTools; page++) {
      final result = await _request('tools/list', {
        'cursor': ?cursor,
      }, timeout: timeout);
      final items = result['tools'];
      if (items is! List) throw _invalid;
      final modern = _info?.modern ?? true;
      for (final item in items) {
        if (item is! Map<String, Object?> || tools.length >= _maxTools) {
          continue;
        }
        final McpTool tool;
        try {
          tool = McpTool.fromJson(item);
        } on FormatException {
          continue;
        }
        if (!names.add(tool.name)) continue;
        if (modern) {
          final specs = _headerSpecs(tool.inputSchema);
          if (specs == null) continue;
          if (specs.isNotEmpty) headers[tool.name] = specs;
        }
        tools.add(tool);
      }
      final next = result['nextCursor'];
      if (next is! String || next.isEmpty || !cursors.add(next)) break;
      cursor = next;
    }
    _toolHeaders = headers;
    return tools;
  }

  /// [cancel] completing aborts the HTTP request (which a modern server
  /// treats as cancellation) and throws McpException('cancelled').
  Future<McpCallResult> callTool(
    String name,
    Map<String, Object?> arguments, {
    Future<void>? cancel,
    void Function()? beforeDispatch,
  }) async {
    final result = await _request(
      'tools/call',
      {'name': name, 'arguments': arguments},
      timeout: callTimeout,
      cancel: cancel,
      beforeDispatch: beforeDispatch,
      tool: name,
      arguments: arguments,
    );
    return McpCallResult.fromJson(result);
  }

  /// Ends a legacy session with DELETE. Failures are ignored: servers expire
  /// abandoned sessions on their own.
  Future<void> close() async {
    final info = _info;
    final session = _sessionId;
    _info = null;
    _connecting = null;
    _sessionId = null;
    if (info == null || info.modern || session == null) return;
    final abort = _Abort(timeout, null);
    try {
      final caller = await _headers?.call() ?? const <String, String>{};
      final request = http.AbortableRequest(
        'DELETE',
        url,
        abortTrigger: abort.future,
      )..followRedirects = false;
      request.headers
        ..addAll(_withoutReserved(caller))
        ..addAll({
          'Mcp-Session-Id': session,
          'MCP-Protocol-Version': info.protocolVersion,
        });
      final response = await _open(request, abort);
      await _collect(response, abort, _smallBody, strict: false);
    } on Object {
      // Best effort only; the session times out on the server anyway.
    } finally {
      abort.dispose();
    }
  }

  /// Probes with `server/discover`. A recognized modern error means a modern
  /// server; anything else means a legacy one, which gets `initialize`.
  Future<McpServerInfo> _detect() async {
    var version = mcpModernVersions.first;
    for (var retried = false; ; retried = true) {
      final _Reply reply;
      try {
        reply = await _post(
          _rpc('server/discover', {'_meta': _meta(version)}),
          headers: {
            'MCP-Protocol-Version': version,
            'Mcp-Method': 'server/discover',
          },
          timeout: timeout,
          legacy: false,
        );
      } on McpException catch (e) {
        // A 2xx that is not JSON-RPC is no modern answer.
        if (e.code != 'protocol_error') rethrow;
        return _initialize();
      }
      _checkAuth(reply);
      final error = reply.error;
      switch (error?['code']) {
        case -32022:
          final supported = switch (error?['data']) {
            {'supported': final Object? list} => _strings(list),
            _ => const <String>[],
          };
          final known = mcpModernVersions.where(supported.contains).firstOrNull;
          if (known == null || retried) throw _unsupported(supported);
          version = known;
          continue;
        case -32020 || -32021:
          throw _failure(reply);
      }
      final result = reply.result;
      if (!reply.ok ||
          result == null ||
          (result['supportedVersions'] is! List &&
              result['capabilities'] is! Map)) {
        return _initialize();
      }
      final supported = _strings(result['supportedVersions']);
      final chosen = supported.isEmpty || supported.contains(version)
          ? version
          : mcpModernVersions.where(supported.contains).firstOrNull;
      if (chosen == null) throw _unsupported(supported);
      final server = switch (result['_meta']) {
        {'io.modelcontextprotocol/serverInfo': final Map info} => info,
        _ => switch (result['serverInfo']) {
          final Map info => info,
          _ => const {},
        },
      };
      return McpServerInfo(
        protocolVersion: chosen,
        modern: true,
        name: _text(server['name']),
        version: _text(server['version']),
        instructions: _text(result['instructions']),
      );
    }
  }

  /// The legacy handshake: `initialize`, keep the session id, then
  /// `notifications/initialized`.
  Future<McpServerInfo> _initialize() async {
    _sessionId = null;
    final reply = await _post(
      _rpc('initialize', {
        'protocolVersion': mcpLegacyVersions.first,
        'capabilities': <String, Object?>{},
        'clientInfo': _clientInfo,
      }),
      headers: const {},
      timeout: timeout,
      legacy: true,
    );
    _checkAuth(reply);
    final result = reply.ok ? reply.result : null;
    if (result == null) throw _failure(reply);
    final version = result['protocolVersion'];
    if (version is! String || !mcpLegacyVersions.contains(version)) {
      throw _unsupported([if (version is String) version]);
    }
    final session = reply.headers['mcp-session-id'];
    if (session != null && !RegExp(r'^[\x21-\x7e]+$').hasMatch(session)) {
      throw const McpException(
        'protocol_error',
        'The MCP server sent an invalid session id.',
      );
    }
    _sessionId = session;
    final initialized = await _post(
      {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
      headers: _legacyHeaders(version),
      timeout: timeout,
      legacy: true,
    );
    _checkAuth(initialized);
    final server = switch (result['serverInfo']) {
      final Map info => info,
      _ => const {},
    };
    return McpServerInfo(
      protocolVersion: version,
      modern: false,
      name: _text(server['name']),
      version: _text(server['version']),
      instructions: _text(result['instructions']),
    );
  }

  Future<Map<String, Object?>> _request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
    Future<void>? cancel,
    void Function()? beforeDispatch,
    String? tool,
    Map<String, Object?>? arguments,
  }) async {
    DateTime? deadline;
    var renewed = false;
    var refreshed = false;
    var rounds = 0;
    var state = const <String, Object?>{};
    while (true) {
      final info = await _connected(cancel);
      final until = deadline ??= DateTime.now().add(timeout);
      final left = until.difference(DateTime.now());
      if (left <= Duration.zero) throw _timedOut;
      final message = _rpc(method, {
        ...params,
        ...state,
        if (info.modern) '_meta': _meta(info.protocolVersion),
      });
      final session = info.modern ? null : _sessionId;
      final _Reply reply;
      try {
        reply = await _post(
          message,
          headers: info.modern
              ? {
                  'MCP-Protocol-Version': info.protocolVersion,
                  'Mcp-Method': method,
                  if (tool != null) 'Mcp-Name': _headerValue(tool),
                  if (tool != null && arguments != null)
                    ..._paramHeaders(tool, arguments),
                }
              : _legacyHeaders(info.protocolVersion),
          timeout: left,
          cancel: cancel,
          beforeDispatch: beforeDispatch,
          legacy: !info.modern,
        );
      } on McpException catch (e) {
        if (!info.modern && (e.code == 'cancelled' || e.code == 'timeout')) {
          _notifyCancelled(message['id'], e.code);
        }
        rethrow;
      }
      _checkAuth(reply);
      // A Connected approval is a one-shot capability. Never repeat the
      // external request after a transport, protocol or session failure.
      if (beforeDispatch != null) {
        final result = reply.ok ? reply.result : null;
        if (result == null) throw _failure(reply);
        if (result['resultType'] == 'input_required') throw _inputRequired;
        return result;
      }
      final code = reply.error?['code'];
      if (!renewed &&
          (code == -32022 || (reply.status == 404 && session != null))) {
        // The session expired or the server changed versions: start over once.
        renewed = true;
        await _renew(info, detect: code == -32022);
        continue;
      }
      if (!refreshed &&
          code == -32020 &&
          info.modern &&
          tool != null &&
          arguments != null) {
        // HeaderMismatch: the tool may want Mcp-Param headers we never saw.
        refreshed = true;
        final before = _paramHeaders(tool, arguments);
        await listTools();
        if (!_sameMap(before, _paramHeaders(tool, arguments))) continue;
      }
      final result = reply.ok ? reply.result : null;
      if (result == null) throw _failure(reply);
      if (result['resultType'] != 'input_required') return result;
      final inputs = result['inputRequests'];
      if ((inputs is Map && inputs.isNotEmpty) || ++rounds > _maxInputRounds) {
        throw _inputRequired;
      }
      // Without input requests the spec lets a client retry at once, echoing
      // requestState; servers use this for load shedding and long work.
      state = {
        if (result['requestState'] case final String value)
          'requestState': value,
      };
      if (rounds > 1) await _pause(until, cancel);
    }
  }

  Future<McpServerInfo> _connected(Future<void>? cancel) {
    if (cancel == null) return connect();
    return Future.any([
      connect(),
      cancel.then<McpServerInfo>(
        (_) => throw _cancelled,
        onError: (Object _) => throw _cancelled,
      ),
    ]);
  }

  /// Starts a new session or detection unless a concurrent request already
  /// did, then waits for it.
  Future<void> _renew(McpServerInfo stale, {required bool detect}) async {
    if (identical(_info, stale)) {
      _info = null;
      _connecting ??= detect ? _detect() : _initialize();
    }
    await connect();
  }

  Future<void> _pause(DateTime until, Future<void>? cancel) async {
    const delay = Duration(seconds: 1);
    if (until.difference(DateTime.now()) <= delay) throw _inputRequired;
    await Future.any([
      Future<void>.delayed(delay),
      if (cancel != null)
        cancel.then<void>(
          (_) => throw _cancelled,
          onError: (Object _) => throw _cancelled,
        ),
    ]);
  }

  /// Sends one JSON-RPC message. Non-2xx answers come back as replies so
  /// callers can tell eras, sessions and authorization apart; transport
  /// failures throw.
  Future<_Reply> _post(
    Map<String, Object?> message, {
    required Map<String, String> headers,
    required Duration timeout,
    required bool legacy,
    Future<void>? cancel,
    void Function()? beforeDispatch,
  }) async {
    final id = message['id'];
    final expectsAnswer = message['method'] is String && id != null;
    final caller = await _headers?.call() ?? const <String, String>{};
    final abort = _Abort(timeout, cancel);
    final request = http.AbortableRequest(
      'POST',
      url,
      abortTrigger: abort.future,
    )..followRedirects = false;
    request.headers
      ..addAll(_withoutReserved(caller))
      ..addAll({
        'Accept': 'application/json, text/event-stream',
        'Content-Type': 'application/json',
        ...headers,
      });
    request.bodyBytes = utf8.encode(jsonEncode(message));
    try {
      beforeDispatch?.call();
      final response = await _open(request, abort);
      final status = response.statusCode;
      final responseHeaders = {
        for (final MapEntry(:key, :value) in response.headers.entries)
          key.toLowerCase(): value,
      };
      if (status < 200 || status > 299) {
        final limit = min(maxResponseBytes, _smallBody);
        final body = await _collect(response, abort, limit, strict: false);
        return _Reply(status, responseHeaders, _decodeReply(body, id));
      }
      if (!expectsAnswer) {
        await _collect(response, abort, _smallBody, strict: false);
        return _Reply(status, responseHeaders, null);
      }
      final type = responseHeaders['content-type'];
      final events =
          type?.split(';').first.trim().toLowerCase() == 'text/event-stream';
      final answer = events
          ? await _readEvents(response, id, abort, legacy: legacy)
          : _decodeReply(
                  await _collect(
                    response,
                    abort,
                    maxResponseBytes,
                    strict: true,
                  ),
                  id,
                ) ??
                (throw _invalid);
      return _Reply(status, responseHeaders, answer);
    } on McpException {
      rethrow;
    } on http.ClientException {
      throw abort.reason == null ? _unreachable : abort.error();
    } on IOException {
      throw abort.reason == null ? _unreachable : abort.error();
    } on FormatException {
      // HTTP rejected a header value; the original message would quote it.
      throw const McpException(
        'protocol_error',
        'A request header has characters HTTP does not allow.',
      );
    } finally {
      abort.dispose();
    }
  }

  Future<http.StreamedResponse> _open(
    http.BaseRequest request,
    _Abort abort,
  ) async {
    final sending = _client.send(request);
    try {
      return await Future.any([
        sending,
        abort.future.then<http.StreamedResponse>((_) => throw abort.error()),
      ]);
    } on Object {
      // A response arriving after we gave up would hold its connection open.
      unawaited(
        sending.then<void>(
          (response) => response.stream.listen(null).cancel(),
          onError: (Object _) {},
        ),
      );
      rethrow;
    }
  }

  /// Reads a whole body. Strict reads fail past [limit]; others keep the
  /// first [limit] bytes, enough to recognize an error message.
  Future<Uint8List> _collect(
    http.StreamedResponse response,
    _Abort abort,
    int limit, {
    required bool strict,
  }) async {
    if (strict && (response.contentLength ?? 0) > limit) {
      unawaited(response.stream.listen(null).cancel());
      throw _tooLarge;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in _body(response, abort)) {
      final room = limit - bytes.length;
      if (chunk.length > room) {
        if (strict) throw _tooLarge;
        bytes.add(chunk.sublist(0, room));
        break;
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  /// Reads SSE until the answer to [id]. Notifications are skipped; requests
  /// from a legacy server are answered on the side.
  Future<Map<String, Object?>> _readEvents(
    http.StreamedResponse response,
    Object? id,
    _Abort abort, {
    required bool legacy,
  }) async {
    final parser = _SseParser();
    var total = 0;
    await for (final chunk in _body(response, abort)) {
      total += chunk.length;
      if (total > maxResponseBytes) throw _tooLarge;
      for (final data in parser.add(chunk)) {
        if (_onEvent(data, id, legacy: legacy) case final answer?) {
          return answer;
        }
      }
    }
    for (final data in parser.close()) {
      if (_onEvent(data, id, legacy: legacy) case final answer?) return answer;
    }
    throw const McpException(
      'protocol_error',
      'The MCP server closed the stream before answering.',
    );
  }

  Map<String, Object?>? _onEvent(
    String data,
    Object? id, {
    required bool legacy,
  }) {
    final Object? value;
    try {
      value = jsonDecode(data);
    } on FormatException {
      return null; // Priming events and keep-alives carry no JSON.
    }
    for (final message in value is List ? value : [value]) {
      if (message is! Map<String, Object?>) continue;
      if (message['method'] is String) {
        // Only legacy servers may ask the client something on a stream.
        if (legacy && message['id'] != null) _answer(message);
        continue;
      }
      if (_answers(message, id)) return message;
    }
    return null;
  }

  /// Answers a legacy server's request without blocking the stream: `ping`
  /// gets an empty result, anything else "method not found", because this
  /// client declares no capabilities.
  void _answer(Map<String, Object?> request) {
    final id = request['id'];
    final reply = request['method'] == 'ping'
        ? {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}}
        : {
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': -32601, 'message': 'Method not found'},
          };
    unawaited(
      _post(
        reply,
        headers: _legacyHeaders(_info?.protocolVersion),
        timeout: timeout,
        legacy: true,
      ).then<void>((_) {}, onError: (Object _) {}),
    );
  }

  /// Legacy servers keep working after a disconnect unless told to stop.
  void _notifyCancelled(Object? id, String why) {
    final version = _info?.protocolVersion;
    unawaited(
      _post(
        {
          'jsonrpc': '2.0',
          'method': 'notifications/cancelled',
          'params': {
            'requestId': id,
            'reason': why == 'timeout' ? 'Timed out.' : 'Cancelled.',
          },
        },
        headers: _legacyHeaders(version),
        timeout: timeout,
        legacy: true,
      ).then<void>((_) {}, onError: (Object _) {}),
    );
  }

  /// [response]'s body, failing with the abort reason once [abort] fires, so
  /// a stalled body obeys the same deadline as the headers.
  Stream<List<int>> _body(http.StreamedResponse response, _Abort abort) {
    StreamSubscription<List<int>>? source;
    late final StreamController<List<int>> controller;
    void stop() {
      if (controller.isClosed) return;
      controller.addError(abort.error());
      unawaited(controller.close());
      unawaited(source?.cancel());
    }

    controller = StreamController<List<int>>(
      sync: true,
      onListen: () {
        source = response.stream.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
        abort.future.then((_) => stop());
      },
      onPause: () => source?.pause(),
      onResume: () => source?.resume(),
      onCancel: () => source?.cancel(),
    );
    return controller.stream;
  }

  Map<String, Object?> _rpc(String method, Map<String, Object?> params) => {
    'jsonrpc': '2.0',
    'id': _nextId++,
    'method': method,
    'params': params,
  };

  Map<String, Object?> get _clientInfo => {
    'name': clientName,
    'version': clientVersion,
  };

  Map<String, Object?> _meta(String version) => {
    'io.modelcontextprotocol/protocolVersion': version,
    'io.modelcontextprotocol/clientInfo': _clientInfo,
    'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
  };

  Map<String, String> _legacyHeaders(String? version) => {
    'MCP-Protocol-Version': ?version,
    'Mcp-Session-Id': ?_sessionId,
  };

  /// `Mcp-Param-*` headers the spec requires for annotated arguments.
  Map<String, String> _paramHeaders(
    String tool,
    Map<String, Object?> arguments,
  ) {
    final headers = <String, String>{};
    for (final spec in _toolHeaders[tool] ?? const <_ParamHeader>[]) {
      Object? value = arguments;
      for (final key in spec.path) {
        value = value is Map ? value[key] : null;
      }
      final text = switch (value) {
        final String string => string,
        bool() || int() => '$value',
        final double number
            when number.isFinite && number == number.truncateToDouble() =>
          '${number.toInt()}',
        _ => null,
      };
      if (text != null) headers['Mcp-Param-${spec.name}'] = _headerValue(text);
    }
    return headers;
  }

  void _checkAuth(_Reply reply) {
    final challenge = reply.headers['www-authenticate'];
    if (reply.status == 401) {
      throw McpException(
        'unauthorized',
        'The MCP server needs authorization.',
        status: 401,
        wwwAuthenticate: challenge,
      );
    }
    if (reply.status == 403) {
      throw McpException(
        'forbidden',
        'The MCP server refused access.',
        status: 403,
        wwwAuthenticate: challenge,
      );
    }
  }
}

/// Deadline and cancellation for one HTTP exchange, from sending the request
/// to the last body byte.
final class _Abort {
  _Abort(Duration timeout, Future<void>? cancel) {
    _timer = Timer(timeout, () => _fire('timeout'));
    cancel?.then(
      (_) => _fire('cancelled'),
      onError: (Object _) => _fire('cancelled'),
    );
  }

  final _done = Completer<void>();
  late final Timer _timer;
  var _disposed = false;
  String? reason;

  Future<void> get future => _done.future;

  void _fire(String why) {
    if (_disposed || _done.isCompleted) return;
    reason = why;
    _done.complete();
  }

  McpException error() => reason == 'cancelled' ? _cancelled : _timedOut;

  void dispose() {
    _disposed = true;
    _timer.cancel();
  }
}

final class _Reply {
  const _Reply(this.status, this.headers, this.message);
  final int status;

  /// Lowercase names.
  final Map<String, String> headers;
  final Map<String, Object?>? message;

  bool get ok => status >= 200 && status <= 299;

  Map<String, Object?>? get error => switch (message?['error']) {
    final Map<String, Object?> value => value,
    _ => null,
  };

  Map<String, Object?>? get result => switch (message?['result']) {
    final Map<String, Object?> value => value,
    _ => null,
  };
}

/// Incremental `text/event-stream` decoding: the WHATWG rules with CR, LF or
/// CRLF line ends, keeping only `message` events.
final class _SseParser {
  _SseParser() {
    _bytes = const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(StringConversionSink.fromStringSink(_decoded));
  }

  final _decoded = StringBuffer();
  late final ByteConversionSink _bytes;
  final _line = StringBuffer();
  final _data = <String>[];
  var _event = '';
  var _afterCr = false;

  /// Feeds bytes and returns the data of each completed event.
  List<String> add(List<int> chunk) {
    _bytes.add(chunk);
    return _split();
  }

  /// Also yields a last event without its blank line; some servers close
  /// the stream right after the final `data:` line.
  List<String> close() {
    _bytes.close();
    final events = _split();
    if (_line.isNotEmpty) {
      _field(_line.toString());
      _line.clear();
    }
    if (_dispatch() case final data?) events.add(data);
    return events;
  }

  List<String> _split() {
    final text = _decoded.toString();
    _decoded.clear();
    final events = <String>[];
    if (text.isEmpty) return events;
    var start = 0;
    if (_afterCr) {
      _afterCr = false;
      if (text.codeUnitAt(0) == 0x0a) start = 1;
    }
    for (var i = start; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit != 0x0a && unit != 0x0d) continue;
      _line.write(text.substring(start, i));
      final line = _line.toString();
      _line.clear();
      if (line.isEmpty) {
        if (_dispatch() case final data?) events.add(data);
      } else {
        _field(line);
      }
      if (unit == 0x0d) {
        if (i + 1 == text.length) {
          _afterCr = true;
        } else if (text.codeUnitAt(i + 1) == 0x0a) {
          i++;
        }
      }
      start = i + 1;
    }
    _line.write(text.substring(start));
    return events;
  }

  void _field(String line) {
    if (line.startsWith(':')) return;
    final colon = line.indexOf(':');
    final name = colon < 0 ? line : line.substring(0, colon);
    var value = colon < 0 ? '' : line.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    if (name == 'data') {
      _data.add(value);
    } else if (name == 'event') {
      _event = value;
    }
  }

  String? _dispatch() {
    final data = _data.join('\n');
    final type = _event;
    _data.clear();
    _event = '';
    return data.isEmpty || (type.isNotEmpty && type != 'message') ? null : data;
  }
}

typedef _ParamHeader = ({List<String> path, String name});

const _schemaKeywords = {
  'items',
  'additionalItems',
  'additionalProperties',
  'unevaluatedItems',
  'unevaluatedProperties',
  'contains',
  'propertyNames',
  'not',
  'if',
  'then',
  'else',
  'allOf',
  'anyOf',
  'oneOf',
  'prefixItems',
};
const _schemaMaps = {
  'patternProperties',
  'dependentSchemas',
  r'$defs',
  'definitions',
};

/// Arguments to mirror into `Mcp-Param-*` headers, or null when an
/// `x-mcp-header` annotation breaks the spec's rules: such a tool must not be
/// offered at all.
List<_ParamHeader>? _headerSpecs(Map<String, Object?> schema) {
  final found = <_ParamHeader>[];
  final names = <String>{};
  var valid = true;
  void visit(Object? node, List<String> path, bool reachable) {
    if (node is! Map<String, Object?>) return;
    if (node.containsKey('x-mcp-header')) {
      final name = node['x-mcp-header'];
      if (reachable &&
          path.isNotEmpty &&
          name is String &&
          RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$").hasMatch(name) &&
          names.add(name.toLowerCase()) &&
          _primitive(node['type'])) {
        found.add((path: path, name: name));
      } else {
        valid = false;
      }
    }
    for (final MapEntry(:key, :value) in node.entries) {
      if (key == 'properties' && value is Map<String, Object?>) {
        // Only chains of `properties` keys are statically reachable.
        for (final MapEntry(key: property, value: child) in value.entries) {
          visit(child, [...path, property], reachable);
        }
      } else if (_schemaMaps.contains(key) && value is Map<String, Object?>) {
        for (final child in value.values) {
          visit(child, path, false);
        }
      } else if (_schemaKeywords.contains(key)) {
        for (final child in value is List ? value : [value]) {
          visit(child, path, false);
        }
      }
    }
  }

  visit(schema, const [], true);
  return valid ? found : null;
}

bool _primitive(Object? type) {
  const allowed = {'string', 'integer', 'boolean'};
  if (type is String) return allowed.contains(type);
  return type is List &&
      type.any(allowed.contains) &&
      type.every((t) => t == 'null' || allowed.contains(t));
}

/// Plain printable ASCII stays as is; anything else, or a value that looks
/// like the sentinel, uses the spec's `=?base64?...?=` form.
String _headerValue(String value) {
  final plain =
      !value.startsWith(' ') &&
      !value.endsWith(' ') &&
      value.codeUnits.every((unit) => unit >= 0x20 && unit <= 0x7e) &&
      !(value.startsWith('=?base64?') && value.endsWith('?='));
  return plain ? value : '=?base64?${base64.encode(utf8.encode(value))}?=';
}

/// Connector headers minus the ones this transport owns, so a stored header
/// cannot break framing or impersonate protocol state.
Map<String, String> _withoutReserved(Map<String, String> headers) => {
  for (final MapEntry(:key, :value) in headers.entries)
    if (!_reserved(key.toLowerCase())) key: value,
};

bool _reserved(String name) =>
    name.startsWith('mcp-') ||
    const {
      'accept',
      'content-type',
      'content-length',
      'host',
      'connection',
      'transfer-encoding',
      'last-event-id',
    }.contains(name);

/// Whether [message] is the response to [id]. Errors may carry a null id
/// when the server could not read ours, and some servers echo a numeric id
/// as a string.
bool _answers(Map<String, Object?> message, Object? id) {
  if (message['method'] != null) return false;
  final echoed = message['id'];
  final same =
      id == null || echoed == id || (echoed != null && '$echoed' == '$id');
  if (message.containsKey('result')) return same;
  return message['error'] is Map && (same || echoed == null);
}

Map<String, Object?>? _decodeReply(List<int> bytes, Object? id) {
  final Object? value;
  try {
    value = jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } on FormatException {
    return null;
  }
  for (final item in value is List ? value : [value]) {
    if (item is Map<String, Object?> && _answers(item, id)) return item;
  }
  return null;
}

McpException _failure(_Reply reply) {
  final error = reply.error;
  if (error != null) {
    final message = error['message'];
    final text = message is String && message.trim().isNotEmpty
        ? String.fromCharCodes(message.trim().runes.take(300))
        : switch (error['code']) {
            final int code => 'The MCP server returned error $code.',
            _ => 'The MCP server returned an error.',
          };
    return McpException(
      'rpc_error',
      text,
      status: reply.ok ? null : reply.status,
    );
  }
  if (!reply.ok) {
    return McpException(
      'http_error',
      'The MCP server answered HTTP ${reply.status}.',
      status: reply.status,
    );
  }
  return _invalid;
}

McpException _unsupported(Iterable<String> versions) {
  final named = versions
      .where(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch)
      .take(5)
      .join(', ');
  return McpException(
    'unsupported_version',
    named.isEmpty
        ? 'The MCP server speaks no protocol version this client supports.'
        : 'The MCP server only speaks $named, which this client does not support.',
  );
}

List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];

String? _text(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

bool _sameMap(Map<String, String> a, Map<String, String> b) =>
    a.length == b.length && a.entries.every((e) => b[e.key] == e.value);
