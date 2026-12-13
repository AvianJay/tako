import 'dart:convert';
import 'dart:math';

import 'package:shelf/shelf.dart';

import 'api.dart';
import 'auth.dart';
import 'events.dart';
import 'grants.dart';
import 'secrets.dart';
import 'store.dart';

typedef _Map = Map<String, Object?>;
const _ttl = Duration(minutes: 5);
const _offline = Duration(seconds: 90);
const _lifetime = Duration(days: 30);
const _terminal = {'completed', 'failed', 'cancelled', 'interrupted'};
const _states = {
  'queued',
  'running',
  'waiting',
  'paused',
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
final _alias = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

/// A Den account token may create a grant only for *that* signed-in device.
/// A Codeaw token never goes in devices and cannot authenticate to ordinary
/// Den APIs. Its only resource is its own bounded, replaceable projection.
final class Codeaw {
  Codeaw(this.store, this.auth, this.grants, this.events);
  final Store store;
  final Auth auth;
  final Grants grants;
  final EventHub events;
  int _nextSweep = 0;

  Future<Response> route(Request request) async {
    if (now() >= _nextSweep) {
      store.db.execute('DELETE FROM codeaw_devices WHERE expires_at<=?', [
        now(),
      ]);
      _nextSweep = now() + const Duration(minutes: 5).inMilliseconds;
    }
    final path = request.url.path;
    final method = request.method;
    final header = request.headers['authorization'] ?? '';
    final token = header.toLowerCase().startsWith('bearer ')
        ? header.substring(7).trim()
        : '';
    if (path == 'v1/codeaw/claim' && method == 'POST') {
      auth.limiter.check('codeaw:claim:${auth.address(request)}');
      return _claim(await body(request, max: 512));
    }
    if (path == 'v1/codeaw/self' || path == 'v1/codeaw/self/withdraw') {
      _publisher(token);
      if (path == 'v1/codeaw/self' && method == 'DELETE') {
        final publisher = _publisher(token);
        return _revoke(
          publisher['viewer_id'] as String,
          publisher['id'] as String,
        );
      }
      final withdraw = path.endsWith('/withdraw');
      if (method != (withdraw ? 'POST' : 'PUT')) fail(404, 'not_found');
      final data = await body(request, max: 16384);
      // Never use a principal from before an await for the actual write.
      return _publish(_publisher(token), data, withdraw: withdraw);
    }

    final viewer = _viewer(token);
    if (path == 'v1/codeaw/codes' && method == 'POST') {
      auth.limiter.check('codeaw:codes:${viewer.id}', limit: 20);
      final data = await body(request, max: 512);
      return _code(_viewer(token), data);
    }
    if (path == 'v1/codeaw/events' && method == 'GET') {
      return Response.ok(
        events.subscribe(
          'codeaw:${viewer.id}',
          authorized: () => store.activeDevice(viewer.id),
        ),
        headers: {
          'content-type': 'text/event-stream',
          'cache-control': 'no-store',
        },
        context: {'shelf.io.buffer_output': false},
      );
    }
    if (path == 'v1/codeaw/devices' && method == 'GET') {
      final devices = store.db.select(
        'SELECT id,name,last_seen_at,expires_at,agents,runs,share_runs '
        'FROM codeaw_devices WHERE viewer_id=? AND expires_at>? ORDER BY name,id',
        [viewer.id, now()],
      );
      return json({'v': 1, 'devices': devices.map(_summary).toList()});
    }
    final parts = request.url.pathSegments;
    if (parts.length >= 4 && parts.take(3).join('/') == 'v1/codeaw/devices') {
      final id = parts[3];
      if (parts.length == 4 && method == 'DELETE') {
        return _revoke(viewer.id, id);
      }
      if (parts.length == 6 && parts[4] == 'runs' && method == 'GET') {
        final rows = store.db.select(
          'SELECT runs FROM codeaw_devices WHERE viewer_id=? AND id=? '
          'AND share_runs=1 AND expires_at>?',
          [viewer.id, id, now()],
        );
        if (rows.isEmpty) fail(404, 'not_found');
        final run = _runs(rows.single)[parts[5]];
        if (run == null) fail(404, 'not_found');
        return json({'v': 1, 'deviceId': id, 'run': run});
      }
    }
    fail(404, 'not_found');
  }

  Device _viewer(String token) {
    final device = store.deviceForToken(token);
    if (device == null) fail(401, 'unauthorized');
    if (device.user.disabled) fail(403, 'account_disabled');
    return device;
  }

  _Map _publisher(String token) {
    if (!token.startsWith('codeaw_')) fail(401, 'unauthorized');
    final rows = store.db.select(
      'SELECT c.* FROM codeaw_devices c JOIN devices d ON d.id=c.viewer_id '
      'JOIN users u ON u.id=d.user_id WHERE c.token_hash=? AND c.expires_at>? '
      'AND d.revoked=0 AND u.disabled=0',
      [digest(token), now()],
    );
    if (rows.isEmpty) fail(401, 'unauthorized');
    return rows.single;
  }

  Response _code(Device viewer, _Map data) {
    _version(data);
    _exact(data, {'v', 'name', 'shareRuns'});
    final name = string(data, 'name', max: 48).trim();
    if (name.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(name)) {
      fail(400, 'invalid_request');
    }
    final shareRuns = boolean(data, 'shareRuns', fallback: false);
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rand = Random.secure();
    final code = List.generate(
      12,
      (_) => alphabet[rand.nextInt(alphabet.length)],
    ).join();
    grants.create(
      'codeaw-v1',
      {'viewer': viewer.id, 'name': name, 'shareRuns': shareRuns},
      token: 'codeaw:$code',
      userId: viewer.user.id,
      lifetime: _ttl,
    );
    return json({
      'v': 1,
      'code':
          '${code.substring(0, 4)}-${code.substring(4, 8)}-${code.substring(8)}',
      'scopes': _scopes(shareRuns),
      'expiresAt': now() + _ttl.inMilliseconds,
    });
  }

  Response _claim(_Map data) {
    _version(data);
    _exact(data, {'v', 'code'});
    final code = normalizeCode(string(data, 'code', max: 24));
    final grant = grants.get('codeaw-v1', 'codeaw:$code', consume: true);
    if (grant == null) fail(400, 'invalid_code');
    final viewer = grant['viewer'] as String;
    final active = store.db.select(
      'SELECT 1 FROM devices d JOIN users u ON u.id=d.user_id WHERE d.id=? '
      'AND d.user_id=? AND d.revoked=0 AND u.disabled=0',
      [viewer, grant['userId']],
    );
    if (active.isEmpty) fail(400, 'invalid_code');
    if (store.db.select(
          'SELECT 1 FROM codeaw_devices WHERE viewer_id=? LIMIT 12',
          [viewer],
        ).length >=
        12) {
      fail(409, 'device_limit');
    }
    final token = 'codeaw_${randomToken()}';
    final id = newId();
    final expires = now() + _lifetime.inMilliseconds;
    final shareRuns = grant['shareRuns'] == true;
    store.db.execute(
      'INSERT INTO codeaw_devices(id,viewer_id,token_hash,name,share_runs,expires_at) VALUES(?,?,?,?,?,?)',
      [id, viewer, digest(token), grant['name'], shareRuns ? 1 : 0, expires],
    );
    _wake(viewer);
    return json({
      'v': 1,
      'deviceId': id,
      'token': token,
      'expiresAt': expires,
      'scopes': _scopes(shareRuns),
    });
  }

  Response _revoke(String viewer, String id) {
    store.db.execute('DELETE FROM codeaw_devices WHERE id=? AND viewer_id=?', [
      id,
      viewer,
    ]);
    if (store.db.updatedRows == 0) fail(404, 'not_found');
    _wake(viewer);
    return json({'v': 1, 'ok': true});
  }

  /// A wake-up is a hint only. No visible data goes on per-user SSE or sync.
  void _wake(String viewer) =>
      events.publish('codeaw:$viewer', 'codeaw', {'v': 1});

  _Map _summary(_Map row) {
    final last = row['last_seen_at'] as int?;
    return {
      'deviceId': row['id'],
      'type': 'codeaw',
      'name': row['name'],
      'online': _online(last),
      'lastSeenAt': last,
      'expiresAt': row['expires_at'],
      'agents': jsonDecode(row['agents'] as String),
      'scopes': _scopes(row['share_runs'] == 1),
      'runs': [
        for (final run in _runs(row).values)
          {
            for (final key in ['id', 'kind', 'state', 'revision'])
              key: run[key],
            if (run.containsKey('attention')) 'attention': run['attention'],
          },
      ],
    };
  }

  Response _publish(_Map row, _Map data, {required bool withdraw}) {
    _version(data);
    _exact(
      data,
      withdraw
          ? {'v', 'selection', 'keep'}
          : {'v', 'selection', 'agents', 'runs'},
    );
    final selection = _int(data['selection']);
    final previous = row['selection'] as int;
    if (selection < previous) fail(409, 'stale_selection');
    final old = _runs(row);
    final result = <String, _Map>{};
    final allowed = row['share_runs'] == 1;
    var agents = row['agents'] as String;
    final last = row['last_seen_at'] as int?;
    if (withdraw) {
      if (!allowed) fail(403, 'scope_denied');
      final keep = strings(data['keep']);
      if (keep.length > 32 || keep.any((id) => !_alias.hasMatch(id))) {
        fail(400, 'invalid_request');
      }
      for (final id in keep) {
        if (old[id] case final run?) result[id] = run;
      }
    } else {
      final advertised = strings(data['agents']);
      if (advertised.length > _agents.length ||
          advertised.toSet().length != advertised.length ||
          !_agents.containsAll(advertised)) {
        fail(400, 'invalid_request');
      }
      agents = jsonEncode(advertised..sort());
      final runs = data['runs'];
      if (runs is! List || runs.length > 32) fail(400, 'invalid_request');
      if (runs.isNotEmpty && !allowed) fail(403, 'scope_denied');
      for (final item in runs) {
        final run = _run(item);
        final id = run['id'] as String;
        if (result.containsKey(id)) fail(400, 'invalid_request');
        final prior = old[id];
        if (prior != null) {
          final before = prior['revision'] as int;
          final after = run['revision'] as int;
          if (after < before ||
              (after == before && jsonEncode(prior) != jsonEncode(run)) ||
              (_terminal.contains(prior['state']) &&
                  prior['state'] != run['state']) ||
              prior['kind'] != run['kind'] ||
              prior['createdAt'] != run['createdAt']) {
            fail(409, 'stale_run');
          }
        }
        result[id] = run;
      }
    }
    final encoded = jsonEncode(result);
    store.db.execute(
      'UPDATE codeaw_devices SET selection=?,agents=?,runs=?,last_seen_at=? '
      'WHERE id=? AND selection<=? AND expires_at>?',
      [
        selection,
        agents,
        encoded,
        withdraw ? last : now(),
        row['id'],
        selection,
        now(),
      ],
    );
    if (store.db.updatedRows != 1) fail(409, 'stale_selection');
    if (row['runs'] != encoded ||
        row['agents'] != agents ||
        (!withdraw && !_online(last))) {
      _wake(row['viewer_id'] as String);
    }
    return json({'v': 1, 'ok': true});
  }
}

bool _online(int? last) =>
    last != null && now() - last < _offline.inMilliseconds;
List<String> _scopes(bool runs) => [
  'presence:publish',
  if (runs) 'runs:publish',
];
Map<String, _Map> _runs(_Map row) =>
    (jsonDecode(row['runs'] as String) as Map).cast<String, _Map>();
void _version(_Map data) {
  if (data['v'] is! int || data['v'] != 1) fail(400, 'unsupported_version');
}

void _exact(_Map data, Set<String> keys) {
  if (data.length != keys.length || !keys.containsAll(data.keys)) {
    fail(400, 'invalid_request');
  }
}

int _int(Object? value, {int minimum = 0}) {
  if (value is! int || value < minimum || value > 9007199254740991) {
    fail(400, 'invalid_request');
  }
  return value;
}

/// Reconstruct from scalars. No opaque event, prompt, title, reason, result,
/// account, session, raw IDs or tool arguments are accepted.
_Map _run(Object? value) {
  if (value is! _Map) fail(400, 'invalid_request');
  _exact(value, {
    'id',
    'kind',
    'state',
    'revision',
    'attempt',
    'createdAt',
    'updatedAt',
    if (value.containsKey('attention')) 'attention',
  });
  final id = string(value, 'id', max: 36);
  if (!_alias.hasMatch(id) ||
      !_states.contains(value['state']) ||
      !_kinds.contains(value['kind'])) {
    fail(400, 'invalid_request');
  }
  if (value.containsKey('attention')) {
    final valid = switch (value['state']) {
      'waiting' => const {'approval', 'input'}.contains(value['attention']),
      'paused' => value['attention'] == 'quota',
      _ => false,
    };
    if (!valid) fail(400, 'invalid_request');
  }
  final created = _int(value['createdAt']);
  return {
    'id': id,
    'kind': value['kind'],
    'state': value['state'],
    if (value.containsKey('attention')) 'attention': value['attention'],
    'revision': _int(value['revision'], minimum: 1),
    'attempt': _int(value['attempt']),
    'createdAt': created,
    'updatedAt': _int(value['updatedAt'], minimum: created),
  };
}
