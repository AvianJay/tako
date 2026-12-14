import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import 'api.dart';
import 'codeaw_services.dart';
import 'secrets.dart';

typedef _Map = Map<String, Object?>;
const _scope = 'memory:sync';
const _kinds = {'memory', 'preference', 'identity'};
final _id = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _controls = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]',
);

/// A grant-specific collection, deliberately separate from account sync and
/// both local memory stores. A principal can confirm only the current version
/// authored by its peer. Old revisions retain provenance, never old text.
final class CodeawMemory {
  CodeawMemory(this.services, this.secrets) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS codeaw_memory (
        grant_id TEXT NOT NULL REFERENCES codeaw_services(id) ON DELETE CASCADE,
        id TEXT NOT NULL,
        kind TEXT NOT NULL,
        value TEXT,
        revision INTEGER NOT NULL,
        origin TEXT NOT NULL,
        author TEXT NOT NULL,
        linked INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY(grant_id,id)
      ) WITHOUT ROWID;
      CREATE UNIQUE INDEX IF NOT EXISTS codeaw_memory_identity
        ON codeaw_memory(grant_id) WHERE kind='identity' AND value IS NOT NULL;
      CREATE TABLE IF NOT EXISTS codeaw_memory_versions (
        grant_id TEXT NOT NULL,
        record_id TEXT NOT NULL,
        revision INTEGER NOT NULL,
        operation TEXT NOT NULL,
        author TEXT NOT NULL,
        action TEXT NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY(grant_id,record_id,revision),
        UNIQUE(grant_id,operation),
        FOREIGN KEY(grant_id,record_id) REFERENCES codeaw_memory(grant_id,id) ON DELETE CASCADE
      ) WITHOUT ROWID;
    ''');
  }
  final CodeawServices services;
  final Secrets secrets;

  // Authenticate each value against its grant, item, author, kind and revision.
  // The Den itself is trusted and can read plaintext. No local profile is stored.
  String _aad(String grant, Row row) =>
      'codeaw:memory:$grant:${row["id"]}:${row["kind"]}:${row["author"]}:${row["revision"]}';

  Future<String?> _seal(String grant, String author, _Map input) async {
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
    final old = _get(grant, id);
    // Preserve the byte representation for an exact retry after a lost receipt.
    if (old != null &&
        old['revision'] == expected + 1 &&
        old['value'] is String &&
        old['author'] == author &&
        old['kind'] == kind &&
        await secrets.decrypt(old['value'] as String, _aad(grant, old)) ==
            value) {
      return old['value'] as String;
    }
    return secrets.encrypt(
      value,
      'codeaw:memory:$grant:$id:$kind:$author:${expected + 1}',
    );
  }

  Database get db => services.store.db;

  Future<Response> route(Request request) async {
    final parts = request.url.pathSegments;
    final self = parts[2] == 'self';
    final path = parts.skip(self ? 4 : 5).toList();
    final history =
        path.length == 2 && _id.hasMatch(path.first) && path.last == 'history';
    final write = request.method == 'POST';
    if (request.url.hasQuery ||
        (write
            ? path.isNotEmpty
            : request.method != 'GET' || path.isNotEmpty && !history)) {
      fail(404, 'not_found');
    }
    final token = CodeawServices.bearer(request);
    ServiceGrant authenticate() => self
        ? services.publisher(token, _scope)
        : services.viewer(token, parts[3], _scope);
    // A collected expired grant cascades to the protected collection and its
    // metadata. Expiry is enforced by authentication even before this cleanup.
    db.execute('DELETE FROM codeaw_services WHERE scope=? AND expires_at<=?', [
      _scope,
      now(),
    ]);
    final before = authenticate();
    if (!write) {
      if (history) return _history(before, path.first);
      final g = before.grantId;
      final records = <_Map>[];
      ResultSet rows() => db.select(
        'SELECT * FROM codeaw_memory WHERE grant_id=? ORDER BY updated_at DESC,id',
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
      if (before != authenticate()) fail(403, 'scope_denied');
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
        'grantId': g,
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
    final sealed = await _seal(before.grantId, author, input);
    final _Map result;
    db.execute('BEGIN IMMEDIATE');
    try {
      // A replacement grant must not inherit a write waiting in the network.
      if (authenticate() != before || input['grantId'] != before.grantId) {
        fail(403, 'scope_denied');
      }
      result = _change(before, author, input, sealed);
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

  Row? _get(String grant, String id) => db.select(
    'SELECT * FROM codeaw_memory WHERE grant_id=? AND id=?',
    [grant, id],
  ).firstOrNull;

  Response _history(ServiceGrant grant, String id) {
    if (_get(grant.grantId, id) == null) fail(404, 'not_found');
    return json({
      'v': 1,
      'grantId': grant.grantId,
      'id': id,
      'history': [
        for (final row in db.select(
          'SELECT * FROM codeaw_memory_versions WHERE grant_id=? AND record_id=? ORDER BY revision DESC',
          [grant.grantId, id],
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

  _Map _change(ServiceGrant grant, String author, _Map input, String? sealed) {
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
    final g = grant.grantId;
    final row = _get(g, id);
    if (action == 'accept') {
      if (row == null ||
          row['value'] == null ||
          row['revision'] != expected ||
          row['author'] == author) {
        fail(409, 'conflict');
      }
      db.execute(
        'UPDATE codeaw_memory SET linked=1 WHERE grant_id=? AND id=? AND revision=?',
        [g, id, expected],
      );
      return _record(_get(g, id)!);
    }
    // An exact replay of the current operation is a receipt, not a new edit.
    final prior = db.select(
      'SELECT * FROM codeaw_memory_versions WHERE grant_id=? AND operation=?',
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
      if (db.select('SELECT id FROM codeaw_memory WHERE grant_id=?', [
            g,
          ]).length >=
          64) {
        fail(409, 'limit');
      }
      if (kind == 'identity' &&
          db.select(
            "SELECT 1 FROM codeaw_memory WHERE grant_id=? AND kind='identity' AND value IS NOT NULL",
            [g],
          ).isNotEmpty) {
        fail(409, 'conflict');
      }
      db.execute(
        'INSERT INTO codeaw_memory(grant_id,id,kind,value,revision,origin,author,linked,updated_at) VALUES(?,?,?,?,1,?,?,0,?)',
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
        'UPDATE codeaw_memory SET value=?,revision=revision+1,author=?,linked=0,updated_at=? WHERE grant_id=? AND id=? AND revision=?',
        [sealed, author, t, g, id, expected],
      );
    }
    db.execute(
      'INSERT INTO codeaw_memory_versions(grant_id,record_id,revision,operation,author,action,updated_at) VALUES(?,?,?,?,?,?,?)',
      [g, id, expected + 1, op, author, action, t],
    );
    return _record(_get(g, id)!);
  }
}
