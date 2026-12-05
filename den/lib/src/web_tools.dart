import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;

import 'api.dart';

/// A built-in web tool failed; [code] is shown to the model.
final class WebToolException implements Exception {
  const WebToolException(this.code, [this.detail]);
  final String code;
  final String? detail;
  @override
  String toString() => detail == null ? code : '$code: $detail';
}

const _pageTypes = {
  'text/html',
  'application/xhtml+xml',
  'text/plain',
  'application/json',
  'text/markdown',
  'text/xml',
  'application/xml',
  'application/rss+xml',
  'application/atom+xml',
};

/// The longest page text returned at once.
const webFetchChars = 20000;

/// Fetches pages and searches the web for runs. [client] must be the
/// network guard's client when private addresses are not allowed: it checks
/// the address each connection really reaches, redirects included.
final class WebTools {
  WebTools(this.client);
  final http.Client client;

  /// A page as readable text, [webFetchChars] at a time from [offset].
  Future<String> fetch(
    String url, {
    int offset = 0,
    Future<void>? cancel,
  }) async {
    final uri = _webUri(url);
    final (bytes, contentType, finalUrl) = await _get(
      uri,
      cancel: cancel,
      maxRedirects: 5,
    );
    final type = contentType.split(';').first.trim().toLowerCase();
    if (type.isNotEmpty && !_pageTypes.contains(type)) {
      throw WebToolException('unsupported_content', type);
    }
    var text = utf8.decode(bytes, allowMalformed: true);
    var title = '';
    if (type.contains('html') || (type.isEmpty && text.contains('<html'))) {
      (title, text) = htmlToText(text);
    } else {
      text = text.replaceAll(RegExp(r'[ \t]+\n'), '\n').trim();
    }
    final start = offset.clamp(0, text.length);
    final end = (start + webFetchChars).clamp(start, text.length);
    final out = StringBuffer();
    out.writeln('URL: $finalUrl');
    if (title.isNotEmpty) out.writeln('Title: $title');
    if (start > 0) out.writeln('(from character $start)');
    out.writeln();
    out.write(text.substring(start, end));
    if (end < text.length) {
      out.write(
        '\n\n[${text.length - end} more characters; call web_fetch again '
        'with offset $end to read on]',
      );
    }
    return out.toString();
  }

  /// Results from the configured search service.
  Future<List<({String title, String url, String snippet})>> search(
    String query, {
    required String kind,
    required String baseUrl,
    required String apiKey,
    int resultCount = 5,
    Future<void>? cancel,
  }) async {
    final count = resultCount.clamp(1, 10);
    final base = _webUri(
      baseUrl.isNotEmpty
          ? baseUrl
          : switch (kind) {
              'tavily' => 'https://api.tavily.com',
              'brave' => 'https://api.search.brave.com',
              'serper' => 'https://google.serper.dev',
              _ => throw const WebToolException('search_not_configured'),
            },
    );
    final root = base.path.replaceFirst(RegExp(r'/+$'), '');
    final uri = switch (kind) {
      'searxng' => base.replace(
        path: root.endsWith('/search') ? root : '$root/search',
        queryParameters: {'q': query, 'format': 'json'},
      ),
      'tavily' || 'serper' => base.replace(
        path: root.endsWith('/search') ? root : '$root/search',
      ),
      'brave' => base.replace(
        path: root.endsWith('/web/search') ? root : '$root/res/v1/web/search',
        queryParameters: {'q': query, 'count': '$count'},
      ),
      'ddgs' => base.replace(
        path: root.endsWith('/search/text') ? root : '$root/search/text',
      ),
      _ => throw const WebToolException('search_not_configured'),
    };
    final payload = switch (kind) {
      'tavily' => {
        'query': query,
        'max_results': count,
        'include_answer': false,
      },
      'serper' => {'q': query, 'num': count},
      'ddgs' => {'query': query, 'max_results': count},
      _ => null,
    };
    final (bytes, _, _) = await _get(
      uri,
      cancel: cancel,
      method: payload == null ? 'GET' : 'POST',
      body: payload == null ? null : jsonEncode(payload),
      headers: {
        if (kind == 'tavily' || (kind == 'ddgs' && apiKey.isNotEmpty))
          'Authorization': 'Bearer $apiKey',
        if (kind == 'brave') 'X-Subscription-Token': apiKey,
        if (kind == 'serper') 'X-API-KEY': apiKey,
      },
    );
    final Object? data;
    try {
      data = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    } on FormatException {
      throw const WebToolException('invalid_search_response');
    }
    final rows = switch (kind) {
      'brave' => ((data as Map?)?['web'] as Map?)?['results'],
      'serper' => (data as Map?)?['organic'],
      _ => (data as Map?)?['results'],
    };
    if (rows is! List) throw const WebToolException('invalid_search_response');
    String field(Map item, String key) =>
        item[key] is String ? item[key] as String : '';
    return [
      for (final item in rows.take(count))
        if (item is Map)
          (
            title: _plain(field(item, 'title')),
            url: field(item, switch (kind) {
              'serper' => 'link',
              'ddgs' => 'href',
              _ => 'url',
            }),
            snippet: _cut(
              _plain(switch (kind) {
                'serper' => field(item, 'snippet'),
                'ddgs' => field(item, 'body'),
                _ =>
                  field(item, 'content').isNotEmpty
                      ? field(item, 'content')
                      : field(item, 'description'),
              }),
              1200,
            ),
          ),
    ];
  }

  /// Sends one request, following at most [maxRedirects] redirects itself so
  /// every hop is checked. A search key is never sent on: search requests
  /// allow no redirects.
  Future<(Uint8List, String, Uri)> _get(
    Uri uri, {
    Future<void>? cancel,
    String method = 'GET',
    Map<String, String> headers = const {},
    String? body,
    int maxRedirects = 0,
  }) async {
    var target = uri;
    for (var hop = 0; ; hop++) {
      final request =
          http.AbortableRequest(method, target, abortTrigger: cancel)
            ..followRedirects = false
            ..headers.addAll({
              'accept':
                  'text/html,application/xhtml+xml,application/json,text/plain;q=0.9,*/*;q=0.5',
              'user-agent': 'Mozilla/5.0 (compatible; TakoDen/0.3)',
              ...headers,
            });
      if (body != null) {
        request.headers['content-type'] = 'application/json';
        request.body = body;
      }
      final http.StreamedResponse response;
      try {
        response = await client
            .send(request)
            .timeout(const Duration(seconds: 25));
      } on http.RequestAbortedException {
        throw const WebToolException('cancelled');
      } on TimeoutException {
        throw const WebToolException('timeout');
      } on ApiException catch (e) {
        throw WebToolException(e.code);
      } on Object {
        throw const WebToolException('unreachable');
      }
      final location = response.headers['location'];
      if (response.statusCode ~/ 100 == 3 &&
          response.statusCode != 304 &&
          location != null &&
          maxRedirects > 0) {
        await response.stream.drain<void>().catchError((_) {});
        if (hop >= maxRedirects) {
          throw const WebToolException('too_many_redirects');
        }
        final next = target.resolve(location);
        if (!{'http', 'https'}.contains(next.scheme) ||
            next.host.isEmpty ||
            next.userInfo.isNotEmpty) {
          throw const WebToolException('invalid_redirect');
        }
        target = next.removeFragment();
        continue;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.stream.drain<void>().catchError((_) {});
        throw WebToolException('http_${response.statusCode}');
      }
      final bytes = BytesBuilder(copy: false);
      try {
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 25),
        )) {
          bytes.add(chunk);
          if (bytes.length > 3 * 1024 * 1024) {
            throw const WebToolException('too_large');
          }
        }
      } on WebToolException {
        rethrow;
      } on http.RequestAbortedException {
        throw const WebToolException('cancelled');
      } on Object {
        throw const WebToolException('unreachable');
      }
      return (
        bytes.takeBytes(),
        response.headers['content-type'] ?? '',
        target,
      );
    }
  }
}

Uri _webUri(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw const WebToolException('invalid_url');
  }
  return uri.removeFragment();
}

String _plain(String value) => html.parseFragment(value).text ?? '';

String _cut(String value, int length) =>
    value.length <= length ? value : '${value.substring(0, length)}…';

/// A page's title and readable text: scripts, navigation and forms are
/// dropped, block elements become line breaks and links keep their URL.
(String, String) htmlToText(String source) {
  final document = html.parse(source);
  final title = (document.querySelector('title')?.text ?? '').trim();
  for (final node in document.querySelectorAll(
    'script,style,noscript,template,svg,canvas,iframe,nav,header,footer,aside,form,button',
  )) {
    node.remove();
  }
  final root =
      document.querySelector('main') ??
      document.querySelector('article') ??
      document.body ??
      document.documentElement;
  if (root == null) return (title, '');
  final out = StringBuffer();
  void walk(dom.Node node) {
    if (node is dom.Text) {
      out.write(node.text.replaceAll(RegExp(r'\s+'), ' '));
      return;
    }
    if (node is! dom.Element) return;
    final tag = node.localName ?? '';
    const blocks = {
      'p',
      'div',
      'section',
      'article',
      'main',
      'li',
      'ul',
      'ol',
      'table',
      'tr',
      'h1',
      'h2',
      'h3',
      'h4',
      'h5',
      'h6',
      'pre',
      'blockquote',
      'br',
      'hr',
      'dl',
      'dt',
      'dd',
      'figure',
      'figcaption',
    };
    final block = blocks.contains(tag);
    if (block) out.write('\n');
    if (tag.length == 2 && tag.startsWith('h') && tag != 'hr') {
      out.write('${'#' * int.parse(tag.substring(1))} ');
    }
    if (tag == 'li') out.write('- ');
    if (tag == 'pre') {
      out.write(node.text);
      out.write('\n');
      return;
    }
    for (final child in node.nodes) {
      walk(child);
    }
    if (tag == 'a') {
      final href = node.attributes['href'] ?? '';
      if (href.startsWith('http://') || href.startsWith('https://')) {
        out.write(' ($href)');
      }
    }
    if (tag == 'td' || tag == 'th') out.write(' | ');
    if (block) out.write('\n');
  }

  walk(root);
  final text = out
      .toString()
      .split('\n')
      .map((line) => line.trim())
      .join('\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  return (title.replaceAll(RegExp(r'\s+'), ' '), text);
}
