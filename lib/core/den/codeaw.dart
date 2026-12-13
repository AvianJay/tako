import '../util/json.dart';

/// No run creation or controls here. This client can only mint/remove its own
/// viewer grants and read the minimal lifecycle projections authorized for it.
abstract interface class CodeawApi {
  Future<List<CodeawDevice>> codeawDevices();
  Future<CodeawPair> pairCodeaw(String name, {required bool shareRuns});
  Future<void> revokeCodeaw(String deviceId);
  Future<CodeawRun> codeawDetail(CodeawRef ref);
  Stream<void> codeawNotices(Future<void> cancel);
}

final _device = RegExp(r'^[0-9a-z]{21}$');
final _alias = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _code = RegExp(
  r'^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$',
);
const _terminal = {'completed', 'cancelled', 'failed', 'interrupted'};
const _states = {
  'queued',
  'running',
  'paused',
  'waiting',
  'cancelling',
  ..._terminal,
};
const _kinds = {
  'interactive',
  'scheduled',
  'background',
  'delegated',
  'observed',
};
const _agents = {'personal', 'claude', 'codex'};
Never _invalid() => throw const FormatException('Invalid Codeaw projection');

int _number(Object? value) =>
    value is int && value >= 0 && value <= 8640000000000000
    ? value
    : _invalid();
DateTime _date(Object? value) =>
    DateTime.fromMillisecondsSinceEpoch(_number(value), isUtc: true);

void checkCodeawVersion(JsonMap value) {
  if (value['v'] is! int || value['v'] != 1) _invalid();
}

String codeawDeviceId(Object? value) =>
    value is String && _device.hasMatch(value) ? value : _invalid();

/// A link carries only aliases. Resolve through the *current* account and
/// device, never by following a supplied server URL or forwarding a token.
final class CodeawRef {
  CodeawRef(String deviceId, this.id) : deviceId = codeawDeviceId(deviceId) {
    if (!_alias.hasMatch(id)) _invalid();
  }
  final String deviceId;
  final String id;

  static CodeawRef? parse(String text) {
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.scheme != 'tako' ||
        uri.host != 'codeaw' ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort) {
      return null;
    }
    final parts = uri.pathSegments;
    if (parts.length != 3 ||
        parts[1] != 'runs' ||
        !_device.hasMatch(parts[0]) ||
        !_alias.hasMatch(parts[2])) {
      return null;
    }
    final ref = CodeawRef(parts[0], parts[2]);
    return ref.link == text ? ref : null;
  }

  String get link => 'tako://codeaw/$deviceId/runs/$id';

  @override
  bool operator ==(Object other) =>
      other is CodeawRef && other.deviceId == deviceId && other.id == id;
  @override
  int get hashCode => Object.hash(deviceId, id);
}

final class CodeawPair {
  const CodeawPair(this.code, this.expiresAt);
  factory CodeawPair.fromJson(JsonMap value, {required bool shareRuns}) {
    checkCodeawVersion(value);
    final code = asString(value['code']);
    final scopes = asList(value['scopes']);
    if (code == null ||
        !_code.hasMatch(code) ||
        scopes == null ||
        scopes.length != (shareRuns ? 2 : 1) ||
        scopes.first != 'presence:publish' ||
        (shareRuns && scopes.last != 'runs:publish')) {
      _invalid();
    }
    return CodeawPair(code, _date(value['expiresAt']));
  }
  final String code;
  final DateTime expiresAt;
}

final class CodeawRun {
  const CodeawRun._(
    this.ref,
    this.kind,
    this.state,
    this.attention,
    this.revision,
    this.attempt,
    this.createdAt,
    this.updatedAt,
  );
  factory CodeawRun.fromJson(
    String deviceId,
    JsonMap json, {
    bool detailed = false,
  }) {
    final state = asString(json['state']);
    final kind = asString(json['kind']);
    final revision = _number(json['revision']);
    final attention = asString(json['attention']);
    if (json.containsKey('attention') && attention == null) _invalid();
    if (attention != null &&
        !((state == 'waiting' &&
                const {'input', 'approval'}.contains(attention)) ||
            (state == 'paused' && attention == 'quota'))) {
      _invalid();
    }
    if (state == null ||
        kind == null ||
        !_states.contains(state) ||
        !_kinds.contains(kind) ||
        revision == 0) {
      _invalid();
    }
    return CodeawRun._(
      CodeawRef(deviceId, asString(json['id']) ?? ''),
      kind,
      state,
      attention,
      revision,
      detailed ? _number(json['attempt']) : null,
      detailed ? _date(json['createdAt']) : null,
      detailed ? _date(json['updatedAt']) : null,
    );
  }
  final CodeawRef ref;
  final String kind;
  final String state;
  final String? attention;
  final int revision;
  final int? attempt;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  bool get terminal => _terminal.contains(state);
}

final class CodeawDevice {
  const CodeawDevice._(
    this.id,
    this.name,
    this.online,
    this.lastSeen,
    this.expiresAt,
    this.agents,
    this.runs,
    this.shareRuns,
  );
  factory CodeawDevice.fromJson(JsonMap value) {
    final id = codeawDeviceId(value['deviceId']);
    final name = asString(value['name']);
    final agents = asList(value['agents']);
    final runs = asList(value['runs']);
    final scopes = asList(value['scopes']);
    if (value['type'] != 'codeaw' ||
        name == null ||
        name.isEmpty ||
        name.length > 48 ||
        agents == null ||
        agents.length > 3 ||
        agents.toSet().length != agents.length ||
        !_agents.containsAll(agents) ||
        runs == null ||
        runs.length > 32 ||
        scopes == null ||
        scopes.toSet().length != scopes.length ||
        !scopes.contains('presence:publish') ||
        !const {'presence:publish', 'runs:publish'}.containsAll(scopes) ||
        (runs.isNotEmpty && !scopes.contains('runs:publish'))) {
      _invalid();
    }
    final summaries = [
      for (final entry in runs)
        CodeawRun.fromJson(id, asMap(entry) ?? _invalid()),
    ];
    if (summaries.map((r) => r.ref).toSet().length != summaries.length) {
      _invalid();
    }
    return CodeawDevice._(
      id,
      name,
      value['online'] == true,
      value['lastSeenAt'] == null ? null : _date(value['lastSeenAt']),
      _date(value['expiresAt']),
      agents.cast<String>(),
      summaries,
      scopes.contains('runs:publish'),
    );
  }
  final String id;
  final String name;
  final bool online;
  final DateTime? lastSeen;
  final DateTime expiresAt;
  final List<String> agents;
  final List<CodeawRun> runs;
  final bool shareRuns;
}

/// A new server snapshot is authoritative for membership (including removals).
/// A first load, repeated wake-up or reconnect is not a fresh terminal result.
final class CodeawActivity {
  Map<CodeawRef, CodeawRun> _previous = {};
  List<CodeawRun> update(List<CodeawDevice> devices) {
    final next = {
      for (final device in devices)
        for (final run in device.runs) run.ref: run,
    };
    final changed = <CodeawRun>[];
    for (final entry in next.entries) {
      final before = _previous[entry.key];
      final after = entry.value;
      if (before != null &&
          (after.revision < before.revision ||
              before.kind != after.kind ||
              (before.terminal && before.state != after.state) ||
              (after.revision == before.revision &&
                  (before.state != after.state ||
                      before.attention != after.attention)))) {
        _invalid();
      }
      if (before != null &&
          !before.terminal &&
          (after.terminal ||
              (after.attention != null &&
                  before.attention != after.attention)) &&
          before.revision < after.revision) {
        changed.add(after);
      }
    }
    _previous = next;
    return changed;
  }
}
