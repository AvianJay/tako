import 'dart:async';
import 'dart:convert';

import 'settings.dart';
import 'store.dart';
import 'web_tools.dart';

/// What a tool returned, as the model will see it.
typedef ToolOutcome = ({String text, bool isError});

/// A tool a run offers to the model.
abstract interface class RunTool {
  /// Unique within a run; letters, digits, `_` and `-`, at most 64.
  String get modelName;
  String get description;

  /// A JSON schema object for the arguments.
  Map<String, Object?> get parameters;

  /// Runs the tool. [cancel] completes when the run is stopped.
  Future<ToolOutcome> call(Map<String, Object?> arguments, Future<void> cancel);
}

/// The tools of one run and what the system prompt says about them.
final class RunToolset {
  const RunToolset({
    this.tools = const [],
    this.connectorIds = const [],
    this.notes = const [],
  });
  final List<RunTool> tools;

  /// Connectors whose tools are offered.
  final List<String> connectorIds;

  /// Instructions from connectors, for the system prompt.
  final List<String> notes;

  RunTool? named(String name) =>
      tools.where((tool) => tool.modelName == name).firstOrNull;

  List<Map<String, Object?>> get definitions => [
    for (final tool in tools)
      {
        'type': 'function',
        'function': {
          'name': tool.modelName,
          'description': tool.description,
          'parameters': tool.parameters,
        },
      },
  ];
}

/// Builds the tools for a run. [connectorIds] null means every connector
/// the user has ready.
typedef RunToolsFactory =
    Future<RunToolset> Function(
      User user, {
      required bool enabled,
      List<String>? connectorIds,
    });

/// The model-facing JSON for a tool's result, cut to [max] characters.
String clipToolText(String text, {int max = 40000}) => text.length <= max
    ? text
    : '${text.substring(0, max)}\n[… ${text.length - max} more characters left out]';

final class _FunctionTool implements RunTool {
  _FunctionTool(this.modelName, this.description, this.parameters, this.run);
  @override
  final String modelName;
  @override
  final String description;
  @override
  final Map<String, Object?> parameters;
  final Future<ToolOutcome> Function(
    Map<String, Object?> arguments,
    Future<void> cancel,
  )
  run;

  @override
  Future<ToolOutcome> call(
    Map<String, Object?> arguments,
    Future<void> cancel,
  ) => run(arguments, cancel);
}

/// The built-in tools the administrator turned on: `web_fetch` and, with a
/// search service set, `web_search`.
Future<List<RunTool>> builtInTools(
  Settings settings,
  WebTools Function({required bool allowPrivate}) webTools,
) async {
  final tools = <RunTool>[];
  final web = settings.webTools;
  if (web['fetch'] == true) {
    tools.add(
      _FunctionTool(
        'web_fetch',
        'Read a web page or text file from the internet. Returns the page '
            'as plain text with links in parentheses, 20,000 characters at a '
            'time; pass offset to read on.',
        {
          'type': 'object',
          'properties': {
            'url': {'type': 'string', 'description': 'An http(s) URL.'},
            'offset': {
              'type': 'integer',
              'description': 'Character to start from (default 0).',
            },
          },
          'required': ['url'],
        },
        (arguments, cancel) async {
          final url = arguments['url'];
          if (url is! String || url.isEmpty) {
            return (text: '{"error":"url is required"}', isError: true);
          }
          final offset = arguments['offset'];
          try {
            final text = await webTools(
              allowPrivate: web['allowPrivateNetworks'] == true,
            ).fetch(url, offset: offset is int ? offset : 0, cancel: cancel);
            return (text: text, isError: false);
          } on WebToolException catch (e) {
            return (text: jsonEncode({'error': '$e'}), isError: true);
          }
        },
      ),
    );
  }
  if (settings.searchReady) {
    tools.add(
      _FunctionTool(
        'web_search',
        'Search the web. Returns titles, URLs and snippets; read a result '
            'with web_fetch when the snippet is not enough.',
        {
          'type': 'object',
          'properties': {
            'query': {'type': 'string', 'description': 'What to search for.'},
          },
          'required': ['query'],
        },
        (arguments, cancel) async {
          final query = arguments['query'];
          if (query is! String || query.trim().isEmpty) {
            return (text: '{"error":"query is required"}', isError: true);
          }
          try {
            final config = await settings.searchConfig();
            final results = await webTools(allowPrivate: true).search(
              query.trim(),
              kind: config.kind,
              baseUrl: config.baseUrl,
              apiKey: config.apiKey,
              resultCount: config.resultCount,
              cancel: cancel,
            );
            return (
              text: jsonEncode({
                'query': query.trim(),
                'results': [
                  for (final r in results)
                    {'title': r.title, 'url': r.url, 'snippet': r.snippet},
                ],
              }),
              isError: false,
            );
          } on WebToolException catch (e) {
            return (text: jsonEncode({'error': '$e'}), isError: true);
          }
        },
      ),
    );
  }
  return tools;
}

/// Names and descriptions of the built-in tools, for `GET /v1/tools`.
List<Map<String, Object?>> builtInToolInfo(Settings settings) => [
  {
    'name': 'web_fetch',
    'description': 'Read a web page.',
    'available': settings.webTools['fetch'] == true,
  },
  {
    'name': 'web_search',
    'description': 'Search the web.',
    'available': settings.searchReady,
  },
];
