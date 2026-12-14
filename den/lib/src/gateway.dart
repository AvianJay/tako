import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

import 'account_store.dart';
import 'api.dart';
import 'body.dart';
import 'config.dart';
import 'providers.dart';
import 'store.dart';

/// One gateway for shared and private providers; authorization precedes I/O.
final class Gateway {
  Gateway(this.upstreams, this.store, {http.Client? client})
    : _client = client ?? http.Client(),
      _injectedClient = client;
  final List<Upstream> upstreams;
  final Store store;
  final http.Client _client;
  final http.Client? _injectedClient;
  late Providers providers;
  late http.Client _ownClient;
  final _modelCache = <String, (DateTime, List<String>)>{};

  void configure(Providers value) {
    providers = value;
    _ownClient =
        _injectedClient ??
        value.guard.client(() => value.settings.allowPrivate);
  }

  void invalidate() {
    _modelCache.clear();
    if (_injectedClient == null) {
      _ownClient.close();
      _ownClient = providers.guard.client(
        () => providers.settings.allowPrivate,
      );
    }
  }

  Future<http.StreamedResponse> _send(
    Provider provider,
    String method,
    String path, {
    String? body,
    String? key,
    Future<void>? abort,
    void Function()? verify,
  }) async {
    await providers.check(provider);
    key ??= await providers.key(provider);
    final request = http.AbortableRequest(
      method,
      Uri.parse('${provider.baseUrl}/$path'),
      abortTrigger: abort,
    )..followRedirects = false;
    request.headers.addAll({
      'accept': 'application/json',
      if (key.isNotEmpty) 'authorization': 'Bearer $key',
    });
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = body;
    }
    verify?.call();
    return (provider.own ? _ownClient : _client)
        .send(request)
        .timeout(const Duration(seconds: 30));
  }

  Future<List<String>> _upstreamModels(
    Provider provider, {
    bool test = false,
    void Function()? verify,
  }) async {
    await providers.check(provider);
    if (!test && provider.models.isNotEmpty) return provider.models;
    final cacheKey =
        '${provider.ownerId}:${provider.id}:${provider.data['updatedAt']}';
    final cached = _modelCache[cacheKey];
    if (!test &&
        cached != null &&
        DateTime.now().difference(cached.$1) < const Duration(minutes: 5)) {
      return cached.$2;
    }
    final response = await _send(provider, 'GET', 'models', verify: verify);
    if (response.statusCode != 200) {
      await response.stream.listen(null).cancel();
      throw StateError('Provider unavailable');
    }
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 15),
    )) {
      bytes.addAll(chunk);
      if (bytes.length > 4 * 1024 * 1024) {
        throw StateError('Provider response too large');
      }
    }
    final value = jsonDecode(utf8.decode(bytes)) as Map;
    final models = [
      for (final item in value['data'] as List)
        if (item is Map && item['id'] is String) item['id'] as String,
    ]..sort();
    _modelCache[cacheKey] = (DateTime.now(), models);
    return models;
  }

  Future<Response> test(Provider provider) async {
    try {
      return json({
        'ok': true,
        'models': await _upstreamModels(provider, test: true),
      });
    } on ApiException {
      rethrow;
    } on Object {
      return json({
        'ok': false,
        'error': 'Provider unavailable or invalid response.',
      });
    }
  }

  Future<Response> models(User user, {void Function()? verify}) async {
    final entries = <Map<String, Object?>>[];
    for (final provider in providers.visible(user)) {
      try {
        for (final model in await _upstreamModels(provider, verify: verify)) {
          entries.add({
            'id': '${provider.prefix}$model',
            'object': 'model',
            'owned_by': provider.name,
          });
        }
      } on ApiException {
        rethrow;
      } on Object {
        /* A sleeping upstream must not hide the others. */
      }
    }
    verify?.call();
    return json({'object': 'list', 'data': entries});
  }

  Future<Response> chatCompletions(
    Request request,
    Device device, {
    void Function()? verify,
  }) async {
    final value = jsonDecode(await readBody(request, 32 * 1024 * 1024));
    if (value is! Map<String, Object?> || value['model'] is! String) {
      fail(400, 'invalid_request');
    }
    final UpstreamChat chat;
    try {
      verify?.call();
      chat = await openChat(device.user, value, verify: verify);
    } on GatewayFailure catch (failure) {
      return failure.response;
    }
    return Response(
      chat.status,
      body: chat.stream,
      headers: {'content-type': chat.contentType, 'cache-control': 'no-cache'},
      context: {'shelf.io.buffer_output': false},
    );
  }

  /// The provider that serves [model] for [user], or null.
  Provider? providerFor(User user, String model) {
    final target = providers
        .visible(user)
        .where((p) => model.startsWith(p.prefix))
        .firstOrNull;
    if (target == null) return null;
    final name = model.substring(target.prefix.length);
    if (target.models.isNotEmpty && !target.models.contains(name)) return null;
    return target;
  }

  /// Sends a chat-completions [body] for [user] to the provider its `model`
  /// names, as the HTTP route does: the model must be one the user may use
  /// (404 `model_not_found`), shared models respect the daily limit (429
  /// `quota_exceeded`), and usage is recorded when the returned stream ends.
  /// Upstream failures throw [GatewayFailure]. Completing [abort] cancels
  /// the request.
  Future<UpstreamChat> openChat(
    User user,
    Map<String, Object?> body, {
    Future<void>? abort,
    void Function()? verify,
  }) async {
    final requested = body['model'];
    if (requested is! String) fail(400, 'invalid_request');
    final target = providerFor(user, requested);
    if (target == null) fail(404, 'model_not_found');
    final model = requested.substring(target.prefix.length);
    final configuredLimit = user.permissions['dailyTokenLimit'] as int?;
    final limit = configuredLimit == -1 ? null : configuredLimit;
    if (!target.own &&
        limit != null &&
        AccountStore(store).sharedToday(user) >= limit) {
      fail(429, 'quota_exceeded');
    }
    final http.StreamedResponse response;
    final String providerKey;
    try {
      providerKey = await providers.key(target);
      response = await _send(
        target,
        'POST',
        'chat/completions',
        body: jsonEncode({...body, 'model': model}),
        key: providerKey,
        abort: abort,
        verify: verify,
      );
    } on ApiException {
      rethrow;
    } on http.RequestAbortedException {
      throw const GatewayFailure(499, 'cancelled', 'The request was stopped.');
    } on Object {
      throw const GatewayFailure(
        502,
        'upstream_unreachable',
        'Cannot reach the model provider.',
      );
    }
    // Upstream diagnostics may contain credentials. Do not relay error bodies.
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = await _upstreamMessage(response, providerKey);
      final status = response.statusCode;
      if (status case 400 || 404 || 413 || 422) {
        throw GatewayFailure(400, 'upstream_rejected', message);
      }
      if (status case 401 || 403) {
        throw const GatewayFailure(
          502,
          'upstream_auth',
          'Upstream authentication failed.',
        );
      }
      if (status == 429) {
        throw GatewayFailure(
          429,
          'upstream_rate_limited',
          'Upstream rate limit reached.',
          headers: {'retry-after': ?response.headers['retry-after']},
        );
      }
      throw GatewayFailure(
        502,
        'upstream_error',
        'Upstream returned HTTP $status.',
      );
    }
    final meter = _UsageMeter();
    Stream<List<int>> stream() async* {
      try {
        await for (final chunk in response.stream) {
          meter.add(chunk);
          verify?.call();
          yield chunk;
        }
      } finally {
        if (store.userById(user.id) != null) {
          store.recordUsage(
            user,
            requested,
            inputTokens: meter.inputTokens,
            outputTokens: meter.outputTokens,
            shared: !target.own,
          );
        }
      }
    }

    return UpstreamChat(
      response.statusCode,
      response.headers['content-type'] ?? 'application/json',
      stream(),
      shared: !target.own,
    );
  }

  void close() {
    _client.close();
    if (_injectedClient == null) _ownClient.close();
  }
}

/// An upstream chat response that passed the gateway's checks. Its [stream]
/// records usage when it ends.
final class UpstreamChat {
  const UpstreamChat(
    this.status,
    this.contentType,
    this.stream, {
    required this.shared,
  });
  final int status;
  final String contentType;
  final Stream<List<int>> stream;
  final bool shared;
}

/// The upstream refused or failed a request; [response] is the gateway's
/// answer to its own clients.
final class GatewayFailure implements Exception {
  const GatewayFailure(
    this.status,
    this.code,
    this.message, {
    this.headers = const {},
  });
  final int status;
  final String code;
  final String message;
  final Map<String, String> headers;

  Response get response =>
      error(status, code, message: message, headers: headers);

  @override
  String toString() => message;
}

const _maxUpstreamErrorBytes = 64 * 1024;

Future<String> _upstreamMessage(
  http.StreamedResponse response,
  String providerKey,
) async {
  final bytes = <int>[];
  try {
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 15),
    )) {
      final remaining = _maxUpstreamErrorBytes - bytes.length;
      bytes.addAll(
        chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
      );
      if (bytes.length == _maxUpstreamErrorBytes) break;
    }
  } catch (_) {
    // Keep the status mapping even if the upstream stops sending its body.
  }

  String? message;
  try {
    final value = jsonDecode(utf8.decode(bytes));
    if (value is Map) {
      final upstreamError = value['error'];
      if (upstreamError is Map && upstreamError['message'] is String) {
        message = upstreamError['message'] as String;
      } else if (value['message'] is String) {
        message = value['message'] as String;
      } else if (upstreamError is String) {
        message = upstreamError;
      }
    }
  } on Object {
    // A non-JSON body is intentionally replaced with a generic message.
  }
  var result = message ?? 'Upstream rejected the request.';
  if (providerKey.isNotEmpty) {
    for (final encoded in {
      Uri.encodeComponent(providerKey),
      Uri.encodeQueryComponent(providerKey),
    }) {
      result = result.replaceAll(
        RegExp(RegExp.escape(encoded), caseSensitive: false),
        '[REDACTED]',
      );
    }
    result = result.replaceAll(providerKey, '[REDACTED]');
  }
  result = result.replaceAll(
    RegExp(r'(?:sk-|tako_)[A-Za-z0-9_.-]+', caseSensitive: false),
    '[REDACTED]',
  );
  return result.length <= 500 ? result : result.substring(0, 500);
}

/// Recognizes the top-level usage object without retaining completion text.
final class _UsageMeter {
  int inputTokens = 0;
  int outputTokens = 0;
  int _depth = 0;
  bool _quoted = false;
  bool _escaped = false;
  String _word = '';
  int _candidate = 0;
  StringBuffer? _usage;
  int _usageDepth = 0;

  void add(List<int> chunk) {
    for (final byte in chunk) {
      final char = String.fromCharCode(byte);
      final capture = _usage;
      if (capture != null) {
        capture.write(char);
        if (capture.length > 65536) {
          _usage = null;
          _usageDepth = 0;
          _candidate = 0;
        }
      }
      if (_quoted) {
        if (_escaped) {
          _escaped = false;
        } else if (char == r'\') {
          _escaped = true;
        } else if (char == '"') {
          _quoted = false;
          if (_usage == null && _depth == 1 && _word == 'usage') _candidate = 1;
        } else if (_word.length < 64) {
          _word += char;
        }
        continue;
      }
      if (char == '"') {
        _quoted = true;
        _word = '';
        continue;
      }
      if (_usage != null) {
        if (char == '{' || char == '[') _usageDepth++;
        if (char == '}' || char == ']') _usageDepth--;
        if (_usageDepth == 0) {
          _read(_usage.toString());
          _usage = null;
          _candidate = 0;
        }
        continue;
      }
      if (_candidate > 0 && char.trim().isNotEmpty) {
        if (_candidate == 1 && char == ':') {
          _candidate = 2;
          continue;
        }
        if (_candidate == 2 && char == '{') {
          _usage = StringBuffer('{');
          _usageDepth = 1;
          _candidate = 0;
          continue;
        }
        _candidate = 0;
      }
      if (char == '{' || char == '[') _depth++;
      if (char == '}' || char == ']') _depth--;
    }
  }

  void _read(String value) {
    try {
      final usage = jsonDecode(value) as Map;
      final input = usage['prompt_tokens'];
      final output = usage['completion_tokens'];
      if (input is int && input >= 0) inputTokens = input;
      if (output is int && output >= 0) outputTokens = output;
    } on FormatException {
      // Incomplete or malformed upstream metadata cannot break the stream.
    }
  }
}
