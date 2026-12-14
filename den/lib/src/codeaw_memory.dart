import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import 'api.dart';
import 'codeaw_services.dart';
import 'secrets.dart';
import 'store.dart';

typedef _Map = Map<String, Object?>;
const _scope = 'memory:sync';
const _kinds = {'memory', 'preference', 'identity'};
final _id = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _controls = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]',
);

/// A collection belongs to its original viewer, not a short-lived bearer.
/// Each request also requires live permission for the attached computer.
/// Old revisions retain provenance, never old text.
final class CodeawMemory {
  CodeawMemory(this.services, this.secrets);
  final CodeawServices services;
  final Secrets secrets;

  // Authenticate each value against its collection, item, author, kind and revision.
  // The Den itself is trusted and can read plaintext. No local profile is stored.
  String _aad(String collection, Row row) =>
      'codeaw:memory:$collection:${row["id"]}:${row["kind"]}:${row["author"]}:${row["revision"]}';

  Future<String?> _seal(String collection, String author, _Map input) async {
    final value = input['value'];
    final id = input['id'];
    final expected = input['expected'];
    final kind = input['kind'];
    if (input['action'] != 'put' ||
        value is! String ||
        id is! String ||
        expected is! int) {
      return null;
    }
    final old = _get(collection, id);
    // Preserve the byte representation for an exact retry after a lost receipt.
    if (old != null &&
        old['revision'] == expected + 1 &&
        old['value'] is String &&
        old['author'] == author &&
        old['kind'] == kind &&
        await secrets.decrypt(old['value'] as String, _aad(collection, old)) ==
            value) {
      return old['value'] as String;
    }
    return secrets.encrypt(
      value,
      'codeaw:memory:$collection:$id:$kind:$author:${expected + 1}',
    );
  }

  Database get db => services.store.db;

  Future<Response> route(Request request) async {
    final parts = request.url.pathSegments;
    final self = parts[2] == 'self';
    final path = parts.skip(self ? 4 : 5).toList();
    final history =
        path.length == 2 && _id.hasMatch(path.first) && path.last == 'history';
    final manage = !self && path.length == 1 && path.first == 'collections';
    final write = request.method == 'POST';
    if (request.url.hasQuery ||
        (manage
            ? (!write && request.method != 'GET')
            : write
            ? path.isNotEmpty
            : request.method != 'GET' || path.isNotEmpty && !history)) {
      fail(404, 'not_found');
    }
    final token = CodeawServices.bearer(request);
    ServiceGrant authenticate() => self
        ? services.publisher(token, _scope)
        : services.viewer(token, parts[3], _scope);
    // Cleanup only credentials. Collection contents never depend on their TTL.
    db.execute('DELETE FROM codeaw_services WHERE scope=? AND expires_at<=?', [
      _scope,
      now(),
    ]);
    final before = authenticate();
    if (manage) return _collections(request, before, authenticate);
    final attached = _attached(before);
    if (!write) {
      if (history) return _history(before, attached, path.first);
      final g = attached ?? '';
      final records = <_Map>[];
      ResultSet rows() => db.select(
        'SELECT * FROM codeaw_memory WHERE collection_id=? ORDER BY updated_at DESC,id',
        [g],
      );
      final snapshot = rows();
      for (final row in snapshot) {
        final sealed = row['value'] as String?;
        final plain = sealed == null
            ? null
            : await secrets.decrypt(sealed, _aad(g, row));
        records.add({..._record(row), 'value': plain});
      }
      // Neither a concurrent delete nor a revoked grant can leak a stale copy
      // across the asynchronous decrypt step.
      if (before != authenticate() || _attached(before) != attached) {
        fail(403, 'scope_denied');
      }
      final current = rows();
      if (current.length != snapshot.length) fail(409, 'conflict');
      for (var i = 0; i < current.length; i++) {
        for (final key in ['id', 'revision', 'linked', 'value']) {
          if (current[i][key] != snapshot[i][key]) fail(409, 'conflict');
        }
      }
      return json({
        'v': 1,
        'deviceId': before.deviceId,
        'grantId': before.grantId,
        'expiresAt': before.expiresAt,
        'records': records,
      });
    }
    services.auth.limiter.check('memory:write:${before.grantId}', limit: 90);
    final input = await body(request, max: 4096);
    final author = self ? 'codeaw' : 'tako';
    if (authenticate() != before || input['grantId'] != before.grantId) {
      fail(403, 'scope_denied');
    }
    final collection = attached ?? newId();
    final sealed = await _seal(collection, author, input);
    final _Map result;
    db.execute('BEGIN IMMEDIATE');
    try {
      // A replacement grant must not inherit a write waiting in the network.
      if (authenticate() != before || input['grantId'] != before.grantId) {
        fail(403, 'scope_denied');
      }
      if (_attached(before) != attached) fail(409, 'conflict');
      if (attached == null) {
        final viewer = before.viewerId;
        if (db.select(
              'SELECT 1 FROM codeaw_memory_collections WHERE viewer_id=? LIMIT 64',
              [viewer],
            ).length >=
            64) {
          fail(409, 'collection_limit');
        }
        db.execute(
          '''
          INSERT INTO codeaw_memory_collections(id,owner_id,viewer_id,device_id,last_device_id,generation)
          SELECT ?,user_id,id,?,?,0 FROM devices WHERE id=? AND revoked=0
        ''',
          [collection, before.deviceId, before.deviceId, viewer],
        );
        if (db.updatedRows != 1) fail(403, 'scope_denied');
      }
      result = _change(collection, author, input, sealed);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    services.wake(before.viewerId);
    return json({
      'v': 1,
      'grantId': before.grantId,
      'id': result['id'],
      'revision': result['revision'],
    });
  }

  String? _attached(ServiceGrant grant) =>
      db
              .select(
                '''
      SELECT c.id FROM codeaw_memory_collections c
      JOIN devices d ON d.id=c.viewer_id AND c.owner_id=d.user_id
      WHERE c.viewer_id=? AND c.device_id=?
    ''',
                [grant.viewerId, grant.deviceId],
              )
              .firstOrNull?['id']
          as String?;

  /// Metadata and lifecycle controls are available to the ORIGINAL viewer
  /// only. Neither a sibling device nor the computer obtains recovery rights.
  /// Rebinding changes the audience: invalidate the grant (and in-flight
  /// operations), then require a new bilateral authorization before reading.
  Future<Response> _collections(
    Request request,
    ServiceGrant grant,
    ServiceGrant Function() authenticate,
  ) async {
    final device = grant.deviceId, viewer = grant.viewerId;
    if (request.method == 'GET') {
      // Make an expired pair available as an unlinked archive, even if the
      // regular pairing sweep has not run yet.
      db.execute(
        'DELETE FROM codeaw_devices WHERE viewer_id=? AND expires_at<=?',
        [viewer, now()],
      );
      final rows = db.select(
        '''
        SELECT c.id,c.device_id,c.last_device_id,c.generation,
               count(m.value) AS live,max(m.updated_at) AS updated_at
        FROM codeaw_memory_collections c JOIN devices d ON d.id=c.viewer_id AND d.user_id=c.owner_id
        LEFT JOIN codeaw_memory m ON m.collection_id=c.id
        WHERE c.viewer_id=? AND (c.device_id IS NULL OR c.device_id=?)
        GROUP BY c.id ORDER BY c.device_id IS NULL, updated_at DESC,c.id
      ''',
        [viewer, device],
      );
      return json({
        'v': 1,
        'grantId': grant.grantId,
        'deviceId': device,
        'collections': [
          for (final r in rows)
            {
              'collectionId': r['id'],
              'attached': r['device_id'] != null,
              'lastDeviceId': r['last_device_id'],
              'generation': r['generation'],
              'count': r['live'],
              'updatedAt': r['updated_at'],
            },
        ],
      });
    }
    services.auth.limiter.check('memory:collections:$viewer', limit: 30);
    final data = await body(request, max: 512);
    final id = data['collectionId'],
        action = data['action'],
        expected = data['expected'];
    if (data.length != 5 ||
        data['v'] is! int ||
        data['v'] != 1 ||
        id is! String ||
        !RegExp(r'^[a-z0-9]{21}$').hasMatch(id) ||
        !const {'link', 'unlink', 'erase'}.contains(action) ||
        expected is! int ||
        expected < 1) {
      fail(400, 'invalid_request');
    }
    db.execute('BEGIN IMMEDIATE');
    try {
      if (authenticate() != grant || data['grantId'] != grant.grantId) {
        fail(403, 'scope_denied');
      }
      final c = db
          .select(
            '''
        SELECT c.device_id FROM codeaw_memory_collections c
        JOIN devices d ON d.id=c.viewer_id AND d.user_id=c.owner_id
        WHERE c.id=? AND c.viewer_id=? AND c.generation=?
      ''',
            [id, viewer, expected],
          )
          .firstOrNull;
      if (c == null ||
          (action == 'unlink'
              ? c['device_id'] != device
              : c['device_id'] != null)) {
        fail(409, 'conflict');
      }
      if (action == 'erase') {
        db.execute('DELETE FROM codeaw_memory_collections WHERE id=?', [id]);
      } else {
        if (action == 'unlink') {
          db.execute(
            'UPDATE codeaw_memory_collections SET device_id=NULL WHERE id=?',
            [id],
          );
        } else {
          if (_attached(grant) != null) fail(409, 'conflict');
          db.execute(
            'UPDATE codeaw_memory_collections SET device_id=?,last_device_id=? WHERE id=?',
            [device, device, id],
          );
          // A new audience must review again, even on the same computer.
          db.execute(
            'UPDATE codeaw_memory SET linked=0 WHERE collection_id=?',
            [id],
          );
        }
        db.execute('DELETE FROM codeaw_services WHERE id=? AND scope=?', [
          grant.grantId,
          _scope,
        ]);
        if (db.updatedRows != 1) fail(403, 'scope_denied');
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    services.wake(viewer);
    return json({
      'v': 1,
      'grantId': grant.grantId,
      'deviceId': device,
      'action': action,
      'collectionId': id,
    });
  }

  _Map _record(Row r) => {
    'id': r['id'],
    'kind': r['kind'],
    'value': r['value'],
    'revision': r['revision'],
    'origin': r['origin'],
    'author': r['author'],
    'linked': r['linked'] == 1,
    'updatedAt': r['updated_at'],
  };

  Row? _get(String collection, String id) => db.select(
    'SELECT * FROM codeaw_memory WHERE collection_id=? AND id=?',
    [collection, id],
  ).firstOrNull;

  Response _history(ServiceGrant grant, String? collection, String id) {
    if (collection == null || _get(collection, id) == null) {
      fail(404, 'not_found');
    }
    return json({
      'v': 1,
      'grantId': grant.grantId,
      'id': id,
      'history': [
        for (final row in db.select(
          'SELECT * FROM codeaw_memory_versions WHERE collection_id=? AND record_id=? ORDER BY revision DESC',
          [collection, id],
        ))
          {
            'revision': row['revision'],
            'author': row['author'],
            'action': row['action'],
            'updatedAt': row['updated_at'],
          },
      ],
    });
  }

  void _bump(String collection) {
    db.execute(
      'UPDATE codeaw_memory_collections SET generation=generation+1 WHERE id=?',
      [collection],
    );
  }

  _Map _change(String g, String author, _Map input, String? sealed) {
    final action = input['action'];
    final id = input['id'];
    final expected = input['expected'];
    final op = input['operation'];
    final kind = input['kind'];
    final value = input['value'];
    final keys = {
      'v',
      'grantId',
      'action',
      'id',
      'expected',
      if (action != 'accept') 'operation',
      if (action == 'put') ...['kind', 'value'],
    };
    if (keys.length != input.length ||
        !keys.containsAll(input.keys) ||
        input['v'] is! int ||
        input['v'] != 1 ||
        !const {'put', 'delete', 'accept'}.contains(action) ||
        id is! String ||
        !_id.hasMatch(id) ||
        expected is! int ||
        expected < 0 ||
        expected > 32 ||
        (action != 'accept' && (op is! String || !_id.hasMatch(op))) ||
        (action == 'put' &&
            (sealed == null ||
                !_kinds.contains(kind) ||
                value is! String ||
                value.isEmpty ||
                value.trim() != value ||
                _controls.hasMatch(value) ||
                value.length > (kind == 'identity' ? 40 : 480)))) {
      fail(400, 'invalid_request');
    }
    final row = _get(g, id);
    if (action == 'accept') {
      if (row == null ||
          row['value'] == null ||
          row['revision'] != expected ||
          row['author'] == author) {
        fail(409, 'conflict');
      }
      if (row['linked'] == 1) return _record(row);
      _bump(g);
      db.execute(
        'UPDATE codeaw_memory SET linked=1 WHERE collection_id=? AND id=? AND revision=?',
        [g, id, expected],
      );
      return _record(_get(g, id)!);
    }
    // An exact replay of the current operation is a receipt, not a new edit.
    final prior = db.select(
      'SELECT * FROM codeaw_memory_versions WHERE collection_id=? AND operation=?',
      [g, op],
    ).firstOrNull;
    if (prior != null) {
      if (row == null ||
          prior['record_id'] != id ||
          prior['revision'] != expected + 1 ||
          row['revision'] != prior['revision'] ||
          prior['action'] != action ||
          prior['author'] != author ||
          row['value'] != sealed ||
          (action == 'put' && row['kind'] != kind)) {
        fail(409, 'conflict');
      }
      return _record(row);
    }
    final t = now();
    if (row == null) {
      if (action != 'put' || expected != 0) fail(409, 'conflict');
      if (db.select('SELECT id FROM codeaw_memory WHERE collection_id=?', [
            g,
          ]).length >=
          64) {
        fail(409, 'limit');
      }
      if (kind == 'identity' &&
          db.select(
            "SELECT 1 FROM codeaw_memory WHERE collection_id=? AND kind='identity' AND value IS NOT NULL",
            [g],
          ).isNotEmpty) {
        fail(409, 'conflict');
      }
      db.execute(
        'INSERT INTO codeaw_memory(collection_id,id,kind,value,revision,origin,author,linked,updated_at) VALUES(?,?,?,?,1,?,?,0,?)',
        [g, id, kind, sealed, author, author, t],
      );
    } else {
      if (row['value'] == null ||
          row['revision'] != expected ||
          (action == 'put' &&
              (kind != row['kind'] ||
                  expected >= 32 ||
                  (row['author'] != author && row['linked'] != 1)))) {
        fail(409, 'conflict');
      }
      db.execute(
        'UPDATE codeaw_memory SET value=?,revision=revision+1,author=?,linked=0,updated_at=? WHERE collection_id=? AND id=? AND revision=?',
        [sealed, author, t, g, id, expected],
      );
    }
    _bump(g);
    db.execute(
      'INSERT INTO codeaw_memory_versions(collection_id,record_id,revision,operation,author,action,updated_at) VALUES(?,?,?,?,?,?,?)',
      [g, id, expected + 1, op, author, action, t],
    );
    return _record(_get(g, id)!);
  }
}
