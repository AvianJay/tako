import 'dart:convert';

import 'api.dart';
import 'config.dart';
import 'permissions.dart';
import 'secrets.dart';
import 'store.dart';

const defaultRunSettings = <String, Object?>{
  'enabled': true,
  'maxPerUser': 3,
  'maxTotal': 10,
  'maxSteps': 24,
};

const defaultWebTools = <String, Object?>{
  'fetch': true,
  'allowPrivateNetworks': false,
};

const searchKinds = ['none', 'searxng', 'tavily', 'brave', 'serper', 'ddgs'];

const defaultSearch = <String, Object?>{
  'kind': 'none',
  'baseUrl': '',
  'resultCount': 5,
};

final class Settings {
  Settings(this.store, this.config, {Secrets? secrets})
    : secrets = secrets ?? Secrets.memory() {
    store.db.execute(
      'INSERT OR IGNORE INTO settings (id, data) VALUES (1, ?)',
      [
        jsonEncode({
          'serverName': 'Tako Den',
          'publicUrl': config.publicUrl,
          'registration': config.registration.name,
          'passwordLogin': true,
          'defaultPermissions': defaultPermissions,
          'userProvidersAllowPrivateNetworks': false,
        }),
      ],
    );
  }
  final Store store;
  final DenConfig config;
  final Secrets secrets;

  Map<String, Object?> get _stored =>
      jsonDecode(
            store.db
                    .select('SELECT data FROM settings WHERE id = 1')
                    .first['data']
                as String,
          )
          as Map<String, Object?>;

  /// The settings as the admin page sees them: groups added in later
  /// versions are filled with their defaults, and secrets become flags.
  Map<String, Object?> get data {
    final result = _stored;
    if (config.publicUrlLocked) result['publicUrl'] = config.publicUrl;
    final search = {...defaultSearch, ...?result['search'] as Map?};
    final apiKey = search.remove('apiKey');
    return {
      ...result,
      'defaultPermissions': {
        ...defaultPermissions,
        ...?result['defaultPermissions'] as Map?,
      },
      'runs': {...defaultRunSettings, ...?result['runs'] as Map?},
      'webTools': {...defaultWebTools, ...?result['webTools'] as Map?},
      'search': {...search, 'hasApiKey': apiKey is String && apiKey.isNotEmpty},
      'publicUrlLocked': config.publicUrlLocked,
    };
  }

  String? get publicUrl => data['publicUrl'] as String?;
  String get registration => data['registration'] as String;
  bool get passwordLogin => data['passwordLogin'] == true;
  bool get allowPrivate => data['userProvidersAllowPrivateNetworks'] == true;
  Map<String, Object?> get runs => (data['runs'] as Map).cast();
  Map<String, Object?> get webTools => (data['webTools'] as Map).cast();

  /// The search service for the web_search tool, with its decrypted key.
  Future<({String kind, String baseUrl, int resultCount, String apiKey})>
  searchConfig() async {
    final stored = {...defaultSearch, ...?_stored['search'] as Map?};
    final cipher = stored['apiKey'];
    return (
      kind: stored['kind'] as String,
      baseUrl: stored['baseUrl'] as String,
      resultCount: stored['resultCount'] as int,
      apiKey: cipher is String ? await secrets.decrypt(cipher, 'search') : '',
    );
  }

  /// Whether web_search can run: a service is chosen and has what it needs.
  bool get searchReady {
    final search = data['search'] as Map;
    return switch (search['kind']) {
      'searxng' || 'ddgs' => (search['baseUrl'] as String).isNotEmpty,
      'tavily' || 'brave' || 'serper' => search['hasApiKey'] == true,
      _ => false,
    };
  }

  Future<Map<String, Object?>> patch(Map<String, Object?> changes) async {
    final result = _stored;
    for (final key in changes.keys) {
      switch (key) {
        case 'serverName':
          final name = string(changes, key, max: 128).trim();
          if (name.isEmpty) fail(400, 'invalid_request');
          result[key] = name;
        case 'publicUrl':
          if (config.publicUrlLocked) fail(400, 'read_only');
          final value = changes[key];
          result[key] = value == null
              ? null
              : httpUrl(
                  string(changes, key),
                ).toString().replaceAll(RegExp(r'/+$'), '');
        case 'registration':
          if (!['closed', 'invite', 'open'].contains(changes[key])) {
            fail(400, 'invalid_request');
          }
          result[key] = changes[key];
        case 'passwordLogin' || 'userProvidersAllowPrivateNetworks':
          result[key] = boolean(changes, key);
        case 'defaultPermissions':
          result[key] = {
            ...?result[key] as Map?,
            ...validatePermissions(changes[key]),
          };
        case 'runs':
          result[key] = {
            ...defaultRunSettings,
            ...?result[key] as Map?,
            ..._runs(changes[key]),
          };
        case 'webTools':
          final value = _object(changes[key]);
          for (final entry in value.entries) {
            if (!defaultWebTools.containsKey(entry.key) ||
                entry.value is! bool) {
              fail(400, 'invalid_request');
            }
          }
          result[key] = {...defaultWebTools, ...?result[key] as Map?, ...value};
        case 'search':
          result[key] = await _search(_object(changes[key]), {
            ...defaultSearch,
            ...?result[key] as Map?,
          });
        default:
          fail(400, 'invalid_request');
      }
    }
    result.remove('publicUrlLocked');
    store.db.execute('UPDATE settings SET data = ? WHERE id = 1', [
      jsonEncode(result),
    ]);
    return data;
  }

  static Map<String, Object?> _object(Object? value) {
    if (value is! Map<String, Object?>) fail(400, 'invalid_request');
    return value;
  }

  static Map<String, Object?> _runs(Object? value) {
    final changes = _object(value);
    const ranges = {
      'maxPerUser': (1, 20),
      'maxTotal': (1, 100),
      'maxSteps': (1, 100),
    };
    for (final entry in changes.entries) {
      if (entry.key == 'enabled') {
        if (entry.value is! bool) fail(400, 'invalid_request');
        continue;
      }
      final range = ranges[entry.key];
      final number = entry.value;
      if (range == null ||
          number is! int ||
          number < range.$1 ||
          number > range.$2) {
        fail(400, 'invalid_request');
      }
    }
    return changes;
  }

  Future<Map<String, Object?>> _search(
    Map<String, Object?> changes,
    Map<String, Object?> current,
  ) async {
    final next = {...current};
    for (final entry in changes.entries) {
      switch (entry.key) {
        case 'kind':
          if (!searchKinds.contains(entry.value)) fail(400, 'invalid_request');
          next['kind'] = entry.value;
        case 'baseUrl':
          final value = string(changes, 'baseUrl', max: 2048).trim();
          next['baseUrl'] = value.isEmpty
              ? ''
              : httpUrl(value).toString().replaceAll(RegExp(r'/+$'), '');
        case 'resultCount':
          final count = entry.value;
          if (count is! int || count < 1 || count > 10) {
            fail(400, 'invalid_request');
          }
          next['resultCount'] = count;
        case 'apiKey':
          final key = string(changes, 'apiKey', max: 4096).trim();
          next['apiKey'] = key.isEmpty
              ? ''
              : await secrets.encrypt(key, 'search');
        default:
          fail(400, 'invalid_request');
      }
    }
    return next;
  }
}
