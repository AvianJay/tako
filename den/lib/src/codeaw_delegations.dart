import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import 'api.dart';
import 'codeaw_services.dart';

typedef _Map = Map<String, Object?>;
const _scope = 'agents:delegate';
final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

/// The authenticated sender reserves one child alias. Only the opposite
/// endpoint can claim it, after local review. A second claim, even a bytewise
/// retry after a lost response, can never authorize a second execution.
final class CodeawDelegations {
  CodeawDelegations(this.services);
  final CodeawServices services;
  Database get db => services.store.db;
  static const _where = ' WHERE grant_id=? AND request_key=?';
  static const _active = "state IN ('pending','running','cancelling')";

  Future<Response> route(Request request) async {
    final p = request.url.pathSegments;
    final pc = p[2] == 'self';
    final tail = p.skip(pc ? 4 : 5).toList();
    final get = request.method == 'GET';
    if (request.url.hasQuery ||
        (!get && request.method != 'POST') ||
        (tail.isNotEmpty &&
            (get || tail.length != 2 || !_uuid.hasMatch(tail.first)))) {
      fail(404, 'not_found');
    }
    final token = CodeawServices.bearer(request);
    ServiceGrant authorize() => pc
        ? services.publisher(token, _scope)
        : services.viewer(token, p[3], _scope);
    final before = authorize();
    final data = get ? null : await body(request, max: 18000);
    // Resolve both device identities, enabled scope and TTL *after* body IO.
    // No awaits across admission, receipts or per-grant quota checks.
    db.execute('BEGIN IMMEDIATE');
    final Response response;
    try {
      final g = authorize();
      if (g != before ||
          (data != null &&
              (data['v'] is! int ||
                  data['v'] != 1 ||
                  data['grantId'] != g.grantId))) {
        fail(403, 'scope_denied');
      }
      final grant = g.grantId;
      final base = {'v': 1, 'grantId': grant};
      db.execute(
        "UPDATE codeaw_delegations SET state=CASE WHEN state='pending' "
        "THEN 'expired' ELSE 'unknown' END,revision=revision+1 "
        'WHERE grant_id=? AND expires_at<=? AND $_active',
        [grant, now()],
      );
      if (data == null) {
        response = json({
          ...base,
          'items': [
            for (final row in db.select(
              'SELECT * FROM codeaw_delegations WHERE grant_id=? ORDER BY rowid DESC',
              [grant],
            ))
              _view(row),
          ],
        });
      } else {
        final direction = pc ? 'toTako' : 'toCodeaw';
        final row = tail.isEmpty
            ? _submit(g, direction, data)
            : _transition(grant, direction, tail.first, tail.last, data);
        response = json({...base, 'item': _view(row)});
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    if (!get) services.wake(before.viewerId);
    return response;
  }

  Row _submit(ServiceGrant g, String direction, _Map data) {
    _fields(data, {
      'key',
      'parent',
      'root',
      'child',
      'direction',
      'depth',
      'expiresAt',
      'budget',
      'box',
    });
    final key = string(data, 'key', max: 36);
    final parent = string(data, 'parent', max: 36);
    final child = string(data, 'child', max: 36);
    final aliases = {key, parent, child};
    if (aliases.length != 3 ||
        !aliases.every(_uuid.hasMatch) ||
        data['root'] != parent ||
        data['depth'] is! int ||
        data['depth'] != 1 ||
        data['budget'] is! int ||
        data['budget'] != 1) {
      fail(400, 'invalid_delegation');
    }
    if (direction != data['direction']) fail(403, 'scope_denied');
    final grant = g.grantId;
    final expires = data['expiresAt'];
    final box = _box(data, 'box');
    if (expires is! int) fail(400, 'invalid_deadline');
    final prior = _get(grant, key);
    if (prior != null) {
      if (prior['direction'] != direction ||
          prior['parent'] != parent ||
          prior['child'] != child ||
          prior['expires_at'] != expires ||
          prior['box'] != box) {
        fail(409, 'idempotency_conflict');
      }
      return prior;
    }
    final t = now();
    if (expires <= t || expires > t + 120000 || expires > g.expiresAt) {
      fail(400, 'invalid_deadline');
    }
    // A previous child is not a new parent, even under a different grant.
    if (db.select(
      'SELECT 1 FROM codeaw_delegations WHERE request_key IN (?,?,?) '
      'OR parent IN (?,?,?) OR child IN (?,?,?) LIMIT 1',
      [...aliases, ...aliases, ...aliases],
    ).isNotEmpty) {
      fail(409, 'delegation_alias_in_use');
    }
    final counts = db.select(
      'SELECT COUNT(*) AS n,MAX($_active) AS busy FROM codeaw_delegations WHERE grant_id=?',
      [grant],
    ).single;
    if (counts['busy'] == 1) fail(409, 'delegation_busy');
    if ((counts['n'] as int) >= 8) fail(429, 'delegation_limit');
    db.execute(
      "INSERT INTO codeaw_delegations VALUES(?,?,?,?,?,?,?,'pending',1,NULL)",
      [grant, key, parent, child, direction, expires, box],
    );
    return _get(grant, key)!;
  }

  Row _transition(
    String grant,
    String direction,
    String key,
    String action,
    _Map data,
  ) {
    final prior = _get(grant, key);
    if (prior == null) fail(404, 'not_found');
    final sender = prior['direction'] == direction;
    if (!{'cancel', 'claim', 'finish'}.contains(action)) fail(404, 'not_found');
    if (sender != (action == 'cancel')) fail(403, 'scope_denied');
    _fields(data, {
      'revision',
      if (action == 'finish') ...{'state', 'result'},
    });
    final revision = data['revision'];
    if (revision is! int || revision < 1 || revision > 3) {
      fail(400, 'invalid_revision');
    }
    final state = switch ((action, revision)) {
      ('claim', 1) => 'running',
      ('cancel', 1) => 'cancelled',
      ('cancel', 2) => 'cancelling',
      ('finish', _) => string(data, 'state', max: 16),
      _ => fail(409, 'stale_delegation'),
    };
    String? result;
    if (action == 'finish') {
      result = _box(data, 'result');
      if (!const {
        (1, 'declined'),
        (2, 'completed'),
        (2, 'unknown'),
        (3, 'cancelled'),
        (3, 'unknown'),
      }.contains((revision, state))) {
        fail(409, 'stale_delegation');
      }
      if (prior['revision'] == revision + 1 &&
          prior['state'] == state &&
          prior['result'] == result) {
        return prior;
      }
    }
    final expected = const ['', 'pending', 'running', 'cancelling'][revision];
    db.execute(
      'UPDATE codeaw_delegations SET revision=revision+1,state=?,result=? '
      '$_where AND revision=? AND state=? AND expires_at>?',
      [state, result, grant, key, revision, expected, now()],
    );
    if (db.updatedRows != 1) fail(409, 'stale_delegation');
    return _get(grant, key)!;
  }

  Row? _get(String grant, String key) => db.select(
    'SELECT * FROM codeaw_delegations$_where',
    [grant, key],
  ).singleOrNull;

  _Map _view(Row r) => {
    'key': r['request_key'],
    'parent': r['parent'],
    'root': r['parent'],
    'child': r['child'],
    'direction': r['direction'],
    'depth': 1,
    'budget': 1,
    'expiresAt': r['expires_at'],
    'box': r['box'],
    'state': r['state'],
    'revision': r['revision'],
    'result': r['result'],
  };

  String _box(_Map data, String name) {
    final value = string(data, name, max: 16384);
    try {
      if (value.length < 40 || base64.encode(base64.decode(value)) != value) {
        fail(400, 'invalid_box');
      }
      return value;
    } on FormatException {
      fail(400, 'invalid_box');
    }
  }

  void _fields(_Map data, Set<String> fields) {
    if (data.length != fields.length + 2 ||
        !data.keys.toSet().containsAll(fields)) {
      fail(400, 'invalid_request');
    }
  }
}
