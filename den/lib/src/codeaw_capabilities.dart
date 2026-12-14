import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import 'api.dart';
import 'codeaw_services.dart';
import 'connectors.dart';
import 'mcp.dart';
import 'secrets.dart';
import 'store.dart';

typedef _Map = Map<String, Object?>;
final _keyPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _name = RegExp(r'^[A-Za-z0-9_.-]{1,80}$');

/// Fixed service routes only, not a general MCP or device proxy. An exact
/// viewer must accept an immutable request before one external dispatch.
final class CodeawCapabilities {
  CodeawCapabilities(this.services, this.connectors);
  final CodeawServices services;
  final Connectors connectors;
  Database get db => services.store.db;
  static const _where = ' WHERE grant_id=? AND request_key=?';

  User _owner(ServiceGrant g) {
    final rows = db.select(
      'SELECT user_id FROM devices WHERE id=? AND revoked=0',
      [g.viewerId],
    );
    if (rows.isEmpty) fail(403, 'scope_denied');
    final user = services.store.userById(rows.single['user_id'] as String);
    if (user == null || user.disabled) fail(403, 'scope_denied');
    return user;
  }

  Future<Response> route(Request request) async {
    final p = request.url.pathSegments;
    final self = p[2] == 'self';
    final mobile = p[self ? 3 : 4] == 'mobile';
    final tail = p.skip(self ? 4 : 5).toList();
    if (request.url.hasQuery || tail.length > 2) fail(404, 'not_found');
    final scope = mobile ? 'mobile:request' : 'connectors:invoke';
    final token = CodeawServices.bearer(request);
    ServiceGrant authenticate() => self
        ? services.publisher(token, scope)
        : services.viewer(token, p[3], scope);
    final g = authenticate();
    void check() {
      if (authenticate() != g) fail(403, 'scope_denied');
    }

    final grant = g.grantId;
    final base = {'v': 1, 'grantId': grant};
    final method = request.method;
    // Pending actions expire. Dispatching actions are never automatically
    // re-queued, even when the server or foreground phone went away.
    db.execute(
      "UPDATE codeaw_requests SET state=CASE state WHEN 'pending' THEN 'expired' ELSE 'unknown' END,revision=revision+1,payload='{}' WHERE grant_id=? AND expires_at<=? AND state IN ('pending','dispatching')",
      [grant, now()],
    );
    if (method == 'GET') {
      if (!self && tail.isEmpty) {
        final rows = db.select(
          "SELECT * FROM codeaw_requests WHERE grant_id=? AND state='pending' ORDER BY rowid LIMIT 8",
          [grant],
        );
        return json({
          ...base,
          'requests': [
            for (final row in rows)
              {
                ..._status(row),
                'payload': jsonDecode(row['payload'] as String),
              },
          ],
        });
      }
      if (!self) fail(404, 'not_found');
      if (tail.length == 1 && _keyPattern.hasMatch(tail.first)) {
        final row = _row(g, tail.first);
        return json({
          ...base,
          ..._status(row),
          if (row['result'] != null)
            'result': jsonDecode(row['result'] as String),
        });
      }
      if (mobile && tail.isEmpty) {
        final rows = db.select(
          'SELECT * FROM codeaw_mobile_presence WHERE grant_id=? AND expires_at>?',
          [grant, now()],
        );
        return json({
          ...base,
          if (rows.isNotEmpty) ...{
            'expiresAt': rows.first['expires_at'],
            'box': rows.first['box'],
          },
        });
      }
      if (!mobile) {
        final user = _owner(g);
        if (tail.isEmpty) {
          return json({
            ...base,
            'connectors': [
              for (final c
                  in connectors.visible(user).where((c) => c.enabled).take(32))
                {'id': c.id, 'name': c.name, 'origin': Uri.parse(c.url).origin},
            ],
          });
        }
        if (tail.length == 2 &&
            tail.first == 'catalog' &&
            _name.hasMatch(tail.last)) {
          final c = connectors.visibleConnector(user, tail.last);
          if (!c.enabled) fail(403, 'scope_denied');
          final tools = await _tools(c, user);
          check();
          _sameConnector(g, c);
          return json({
            ...base,
            'connectorId': c.id,
            'name': c.name,
            'origin': Uri.parse(c.url).origin,
            'tools': [
              for (final t in tools.take(24))
                {
                  'tool': t.name,
                  'signature': _signature(c, t),
                  'schema': t.inputSchema,
                },
            ],
          });
        }
      }
      fail(404, 'not_found');
    }
    final data = await body(request, max: 20000);
    check();
    if (data['v'] is! int || data['v'] != 1 || data['grantId'] != grant) {
      fail(403, 'scope_denied');
    }
    if (!self && mobile && method == 'PUT' && tail.isEmpty) {
      _fields(data, {'expiresAt', 'box'});
      final expires = _deadline(data, g, 60000);
      final box = _box(data);
      db.execute(
        'INSERT INTO codeaw_mobile_presence VALUES (?,?,?) ON CONFLICT(grant_id) DO UPDATE SET expires_at=excluded.expires_at,box=excluded.box',
        [grant, expires, box],
      );
      return json({...base, 'ok': true});
    }
    if (method != 'POST') fail(404, 'not_found');
    if (self && tail.isEmpty) {
      _fields(data, {'key', 'expiresAt', 'payload'});
      final key = string(data, 'key', max: 36);
      final payload = data['payload'];
      if (!_keyPattern.hasMatch(key) || payload is! _Map) {
        fail(400, 'invalid_request');
      }
      final expires = _deadline(data, g, 120000);
      final fingerprint = digest(
        jsonEncode([
          g.viewerId,
          g.deviceId,
          grant,
          scope,
          key,
          expires,
          payload,
        ]),
      );
      final prior = db.select('SELECT * FROM codeaw_requests$_where', [
        grant,
        key,
      ]);
      if (prior.isNotEmpty) {
        if (prior.first['fingerprint'] != fingerprint) {
          fail(409, 'idempotency_conflict');
        }
        return json({...base, ..._status(prior.first)});
      }
      if (mobile) {
        _box(payload);
        if (payload.length != 1) fail(400, 'invalid_request');
        if (db.select(
          'SELECT 1 FROM codeaw_mobile_presence WHERE grant_id=? AND expires_at>?',
          [grant, now()],
        ).isEmpty) {
          fail(409, 'phone_offline');
        }
      } else {
        if (payload.length != 4 ||
            !payload.keys.toSet().containsAll({
              'connectorId',
              'tool',
              'signature',
              'arguments',
            }) ||
            payload['arguments'] is! _Map ||
            utf8.encode(jsonEncode(payload['arguments'])).length > 4096) {
          fail(400, 'invalid_request');
        }
        final c = await _target(g, payload);
        check();
        payload['origin'] = Uri.parse(c.url).origin;
        payload['name'] = c.name;
      }
      if (now() >= expires) fail(409, 'expired');
      final count =
          db.select(
                'SELECT count(*) AS n FROM codeaw_requests WHERE grant_id=?',
                [grant],
              ).single['n']
              as int;
      if (count >= 32) fail(429, 'request_limit');
      db.execute(
        "INSERT OR IGNORE INTO codeaw_requests VALUES(?,?,?,?,?,'pending',1,NULL)",
        [grant, key, expires, fingerprint, jsonEncode(payload)],
      );
      final inserted = _row(g, key);
      if (inserted['fingerprint'] != fingerprint) {
        fail(409, 'idempotency_conflict');
      }
      services.wake(g.viewerId);
      return json({...base, ..._status(inserted)});
    }
    if (self || tail.length != 2 || !_keyPattern.hasMatch(tail.first)) {
      fail(404, 'not_found');
    }
    final key = tail.first;
    final row = _row(g, key);
    final completing = mobile && tail.last == 'complete';
    if (!completing && tail.last != 'decide') fail(404, 'not_found');
    _fields(data, {
      'digest',
      'revision',
      'expiresAt',
      if (completing) 'box' else 'allow',
    });
    if (data['digest'] != row['fingerprint'] ||
        data['revision'] is! int ||
        data['revision'] != (completing ? 2 : 1) ||
        data['expiresAt'] is! int ||
        data['expiresAt'] != row['expires_at'] ||
        row['revision'] != data['revision'] ||
        row['state'] != (completing ? 'dispatching' : 'pending') ||
        (row['expires_at'] as int) <= now()) {
      fail(409, 'stale_decision');
    }
    void move(String state, {String? result}) {
      check();
      db.execute(
        "UPDATE codeaw_requests SET state=?,revision=revision+1,result=?,payload='{}' $_where AND state=? AND revision=? AND expires_at>?",
        [state, result, grant, key, row['state'], row['revision'], now()],
      );
      if (db.updatedRows != 1) fail(409, 'stale_decision');
    }

    if (completing) {
      move('returned', result: jsonEncode({'box': _box(data)}));
    } else if (!boolean(data, 'allow')) {
      move('declined');
    } else if (mobile) {
      // No second lease on a repeated HTTP request.
      move('dispatching');
    } else {
      final payload = jsonDecode(row['payload'] as String) as _Map;
      final c = await _target(g, payload, refresh: true);
      check();
      final user = _owner(g);
      _sameConnector(g, c);
      move('dispatching');
      var state = 'unknown';
      String? result;
      try {
        final output = await connectors
            .callConnected(
              c,
              user,
              payload['tool'] as String,
              payload['arguments'] as _Map,
              () {
                check();
                _sameConnector(g, c);
                if ((row['expires_at'] as int) <= now() ||
                    _row(g, key)['state'] != 'dispatching') {
                  fail(409, 'stale_decision');
                }
              },
            )
            .timeout(const Duration(seconds: 20));
        final text = output.text;
        result = jsonEncode({
          'text': text.length > 4000 ? text.substring(0, 4000) : text,
          'truncated': text.length > 4000,
          'isError': output.isError,
        });
        state = 'returned';
      } on Object {
        // Upstream might have committed. No retries or raw diagnostics.
      }
      check();
      db.execute(
        "UPDATE codeaw_requests SET state=?,revision=3,result=? $_where AND state='dispatching' AND expires_at>?",
        [state, result, grant, key, now()],
      );
    }
    services.wake(g.viewerId);
    return json({...base, ..._status(_row(g, key))});
  }

  Row _row(ServiceGrant g, String key) {
    final rows = db.select('SELECT * FROM codeaw_requests$_where', [
      g.grantId,
      key,
    ]);
    if (rows.isEmpty) fail(404, 'not_found');
    return rows.single;
  }

  _Map _status(Row r) => {
    'key': r['request_key'],
    'expiresAt': r['expires_at'],
    'revision': r['revision'],
    'state': r['state'],
    'digest': r['fingerprint'],
  };
  int _deadline(_Map d, ServiceGrant g, int limit) {
    final n = d['expiresAt'];
    if (n is! int || n <= now() || n > now() + limit || n > g.expiresAt) {
      fail(400, 'invalid_deadline');
    }
    return n;
  }

  void _fields(_Map d, Set<String> fields) {
    if (d.length != fields.length + 2 ||
        !d.keys.toSet().containsAll({'v', 'grantId', ...fields})) {
      fail(400, 'invalid_request');
    }
  }

  String _box(_Map d) {
    final box = string(d, 'box', max: 16384);
    try {
      if (box.length < 40 || base64.encode(base64.decode(box)) != box) {
        fail(400, 'invalid_box');
      }
      return box;
    } on FormatException {
      fail(400, 'invalid_box');
    }
  }

  String _signature(Connector c, McpTool tool) =>
      digest(jsonEncode([c.id, c.url, c.updatedAt, tool.toJson()]));
  Future<List<McpTool>> _tools(
    Connector c,
    User user, {
    bool refresh = false,
  }) async {
    try {
      final (tools, _) = await connectors
          .tools(c, user, refresh: refresh)
          .timeout(const Duration(seconds: 15));
      // Hints only narrow the menu. They never grant permission.
      return tools
          .where(
            (t) =>
                t.readOnly &&
                t.annotations['destructiveHint'] != true &&
                _name.hasMatch(t.name) &&
                !c.disabledTools.contains(t.name) &&
                utf8.encode(jsonEncode(t.inputSchema)).length <= 2048,
          )
          .toList();
    } on Object {
      fail(409, 'connector_unavailable');
    }
  }

  void _sameConnector(ServiceGrant g, Connector connector) {
    final current = connectors.visibleConnector(_owner(g), connector.id);
    if (!current.enabled ||
        current.updatedAt != connector.updatedAt ||
        current.url != connector.url ||
        jsonEncode(current.disabledTools) !=
            jsonEncode(connector.disabledTools)) {
      fail(409, 'connector_changed');
    }
  }

  Future<Connector> _target(
    ServiceGrant g,
    _Map data, {
    bool refresh = false,
  }) async {
    final user = _owner(g);
    final c = connectors.visibleConnector(
      user,
      string(data, 'connectorId', max: 80),
    );
    if (!c.enabled) fail(403, 'scope_denied');
    final tools = await _tools(c, user, refresh: refresh);
    _sameConnector(g, c);
    final exact = tools.where((t) => t.name == data['tool']);
    if (exact.length != 1 || _signature(c, exact.single) != data['signature']) {
      fail(409, 'connector_changed');
    }
    return c;
  }
}
