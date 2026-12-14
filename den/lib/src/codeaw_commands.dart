import 'dart:convert';
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import 'api.dart';
import 'codeaw_delivery.dart';
import 'codeaw_services.dart';
import 'secrets.dart';

typedef _Map = Map<String, Object?>;
const _scope = 'commands:execute';
const _live = {'queued', 'running', 'waiting', 'cancelling'};
const _terminal = {'completed', 'failed', 'cancelled', 'interrupted'};
final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

/// Delivery and owner execution are deliberately different records. Payloads
/// and result content are AES-GCM envelopes. The relay never receives a key.
final class CodeawCommands {
  CodeawCommands(this.services);
  final CodeawServices services;
  Database get db => services.store.db;
  static const _rows = '''
    SELECT c.*, d.viewer_id,d.target_id,d.request_key,d.expires_at
    FROM codeaw_commands c JOIN codeaw_delivery d ON d.id=c.delivery_id
    WHERE c.grant_id=?''';

  Future<Response> route(Request request) async {
    final p = request.url.pathSegments;
    final self = p[2] == 'self';
    final tail = p.skip(self ? 4 : 5).toList();
    if (tail.length > 2 || request.url.hasQuery) fail(404, 'not_found');
    final token = CodeawServices.bearer(request);
    ServiceGrant authenticate() => self
        ? services.publisher(token, _scope)
        : services.viewer(token, p[3], _scope);
    final before = authenticate();
    final method = request.method;
    final data = method == 'GET' ? null : await body(request, max: 32768);
    // Never carry authority across an await. No further yields until commit.
    final grant = authenticate();
    if (before != grant ||
        (data != null &&
            (data['grantId'] != grant.grantId ||
                data['v'] is! int ||
                data['v'] != 1))) {
      fail(403, 'scope_denied');
    }
    final journal = CodeawDelivery(
      services.store,
      permit: (i) =>
          i.viewer == grant.viewerId &&
          i.target == grant.deviceId &&
          grant.expiresAt > now() &&
          db.select(
            'SELECT 1 FROM codeaw_services WHERE id=? AND device_id=? AND scope=? AND expires_at>?',
            [grant.grantId, grant.deviceId, _scope, now()],
          ).isNotEmpty,
    );
    if (method == 'GET' && tail.isEmpty) return _list(grant, journal, self);
    if (data == null) fail(404, 'not_found');
    if (self &&
        method == 'PUT' &&
        tail.length == 1 &&
        tail[0] == 'capabilities') {
      _exact(data, {'personal', 'box'});
      final proof = _box(data);
      final personal = boolean(data, 'personal');
      final previous = db.select(
        'SELECT personal FROM codeaw_capabilities WHERE grant_id=?',
        [grant.grantId],
      );
      db.execute(
        'INSERT INTO codeaw_capabilities VALUES(?,?,?,?) ON CONFLICT(grant_id) DO UPDATE SET personal=excluded.personal,seen_at=excluded.seen_at,proof=excluded.proof',
        [grant.grantId, personal ? 1 : 0, now(), proof],
      );
      if (previous.isEmpty ||
          previous.first['personal'] != (personal ? 1 : 0)) {
        services.wake(grant.viewerId);
      }
      return json({'v': 1, 'ok': true});
    }
    if (!self && method == 'POST' && tail.isEmpty) {
      return _submit(grant, journal, data);
    }
    if (tail.length != 2 || !_uuid.hasMatch(tail.first)) fail(404, 'not_found');
    final rows = db.select('$_rows AND d.request_key=?', [
      grant.grantId,
      tail.first,
    ]);
    if (rows.isEmpty) fail(404, 'not_found');
    final row = rows.single;
    final intent = _intent(row);
    Delivery delivery;
    if (!self && method == 'POST' && tail.last == 'withdraw') {
      _exact(data, {});
      delivery = journal.withdraw(intent);
    } else if (self && method == 'POST' && tail.last == 'receive') {
      _exact(data, {});
      delivery = journal.receive(intent);
    } else if (self && method == 'PUT' && tail.last == 'ack') {
      _exact(data, {'revision', 'runId'});
      final id = data['runId'];
      if ((id != null && (id is! String || !_uuid.hasMatch(id))) ||
          data['revision'] is! int ||
          data['revision'] != 2) {
        fail(400, 'invalid_ack');
      }
      final task = _task(intent.kind);
      if (!task && id != null && id != intent.resource) fail(409, 'wrong_run');
      final status = journal.status(intent);
      // An ACK can be lost after admission. Accept only a receipt for a
      // previously delivered (never withdrawn or pending) expired command.
      // Do not change its delivery history, re-open it or dispatch it again.
      if (status.state == DeliveryState.expired &&
          status.revision == 3 &&
          id != null) {
        delivery = status;
      } else {
        delivery = journal.acknowledge(
          intent,
          revision: 2,
          ownerRunAlias: id as String?,
        );
      }
      if (id != null && task) {
        if (row['run_alias'] != null && row['run_alias'] != id) {
          fail(409, 'wrong_run');
        }
        db.execute(
          'UPDATE codeaw_commands SET run_alias=? WHERE delivery_id=? AND run_alias IS NULL',
          [id, delivery.id],
        );
      }
    } else if (self && method == 'PUT' && tail.last == 'progress') {
      _exact(data, {'runId', 'revision', 'state', 'box'});
      delivery = journal.status(intent);
      if (!_task(intent.kind) ||
          row['run_alias'] == null ||
          row['run_alias'] != data['runId'] ||
          !{
            DeliveryState.accepted,
            DeliveryState.expired,
          }.contains(delivery.state)) {
        fail(409, 'wrong_run');
      }
      final revision = _number(data['revision']);
      final state = string(data, 'state', max: 16);
      final result = _box(data);
      final prior = row['run_revision'] as int;
      if (revision == 0 ||
          revision < prior ||
          (!_live.contains(state) && !_terminal.contains(state)) ||
          (revision == prior &&
              (row['result'] != result || row['run_state'] != state)) ||
          (_terminal.contains(row['run_state']) && revision != prior)) {
        fail(409, 'stale_run');
      }
      if (revision > prior) {
        db.execute(
          'UPDATE codeaw_commands SET run_revision=?,run_state=?,result=?,updated_at=? WHERE delivery_id=?',
          [revision, state, result, now(), delivery.id],
        );
      }
    } else {
      fail(404, 'not_found');
    }
    services.wake(grant.viewerId);
    return json({
      'v': 1,
      'grantId': grant.grantId,
      'key': intent.key,
      'delivery': delivery.state.name,
      'deliveryRevision': delivery.revision,
    });
  }

  Response _submit(ServiceGrant grant, CodeawDelivery journal, _Map data) {
    _exact(data, {
      'key',
      'kind',
      'resource',
      'expectedRevision',
      'expiresAt',
      'box',
    });
    final key = string(data, 'key', max: 36);
    final resource = string(data, 'resource', max: 36);
    final expected = _number(data['expectedRevision']);
    final kind = IntentKind.values
        .where((k) => k.name == data['kind'])
        .firstOrNull;
    final expires = _number(data['expiresAt']);
    final box = _box(data);
    if (!_uuid.hasMatch(key) ||
        kind == null ||
        kind == IntentKind.pause ||
        kind == IntentKind.resume ||
        expires > grant.expiresAt ||
        (kind == IntentKind.create
            ? resource != 'personal' || expected != 0
            : !_uuid.hasMatch(resource) || expected == 0)) {
      fail(400, 'invalid_intent');
    }
    final intent = (
      viewer: grant.viewerId,
      target: grant.deviceId,
      key: key,
      kind: kind,
      resource: resource,
      expectedRevision: expected,
      payloadDigest: digest(box),
      expiresAt: expires,
    );
    db.execute('BEGIN IMMEDIATE');
    late final Delivery delivery;
    try {
      final existing = db.select('$_rows AND d.request_key=?', [
        grant.grantId,
        key,
      ]);
      if (existing.isNotEmpty) {
        delivery = journal.status(intent);
      } else {
        if (grant.expiresAt <= now()) fail(403, 'scope_denied');
        if (kind != IntentKind.create) {
          final target = db.select(
            '$_rows AND c.run_alias=? AND c.run_revision=?',
            [grant.grantId, resource, expected],
          );
          if (target.length != 1) fail(409, 'stale_run');
          final state = target.single['run_state'];
          if (kind == IntentKind.followup
              ? state != 'completed'
              : kind == IntentKind.cancel
              ? !_live.contains(state) || state == 'cancelling'
              : state != 'waiting') {
            fail(409, 'stale_run');
          }
        }
        final count =
            db.select(
                  'SELECT COUNT(*) AS total FROM codeaw_commands WHERE grant_id=?',
                  [grant.grantId],
                ).first['total']
                as int;
        if (count >= 64) fail(429, 'command_limit');
        delivery = journal.enqueue(intent);
        db.execute(
          'INSERT INTO codeaw_commands(delivery_id,grant_id,kind,resource,expected,box,updated_at) VALUES(?,?,?,?,?,?,?)',
          [
            delivery.id,
            grant.grantId,
            kind.name,
            resource,
            expected,
            box,
            now(),
          ],
        );
      }
      db.execute('COMMIT');
    } on Object {
      db.execute('ROLLBACK');
      rethrow;
    }
    services.wake(grant.viewerId);
    return json({
      'v': 1,
      'key': key,
      'delivery': delivery.state.name,
      'deliveryRevision': delivery.revision,
      'grantId': grant.grantId,
    });
  }

  Response _list(ServiceGrant grant, CodeawDelivery journal, bool self) {
    // A viewer can use this lower bound to check the deadline for a lost
    // receipt. A missing row is never proof of non-execution.
    final observedAt = now();
    // FIFO lease selection; viewers still see the most recent entry first.
    final rows = db.select('$_rows ORDER BY c.rowid ${self ? 'ASC' : 'DESC'}', [
      grant.grantId,
    ]);
    final entries = <_Map>[];
    final known = <_Map>[];
    for (final row in rows) {
      final intent = _intent(row);
      final delivery = journal.status(intent);
      if (self) {
        if (_task(intent.kind) && row['run_alias'] != null) {
          known.add({
            'key': intent.key,
            'runId': row['run_alias'],
            'revision': row['run_revision'],
          });
        }
        if (!{
              DeliveryState.pending,
              DeliveryState.delivered,
            }.contains(delivery.state) ||
            entries.length >= 4) {
          continue;
        }
      }
      entries.add({
        'key': intent.key,
        'kind': intent.kind.name,
        'resource': intent.resource,
        'expectedRevision': intent.expectedRevision,
        'expiresAt': intent.expiresAt,
        'delivery': delivery.state.name,
        'deliveryRevision': delivery.revision,
        if (self) 'box': row['box'],
        if (!self && row['run_alias'] != null) 'runId': row['run_alias'],
        if (!self && row['result'] != null)
          'result': {
            'state': row['run_state'],
            'revision': row['run_revision'],
            'box': row['result'],
            'updatedAt': row['updated_at'],
          },
      });
    }
    final caps = db.select(
      'SELECT personal,seen_at,proof FROM codeaw_capabilities WHERE grant_id=?',
      [grant.grantId],
    );
    return json({
      'v': 1,
      'grantId': grant.grantId,
      'commands': entries,
      if (!self) 'observedAt': observedAt,
      if (self) 'known': known,
      if (!self && caps.isNotEmpty) 'proof': caps.first['proof'],
      if (!self)
        'executors': [
          if (caps.isNotEmpty && caps.first['personal'] == 1) 'personal',
        ],
    });
  }

  static DeliveryIntent _intent(_Map row) => (
    viewer: row['viewer_id'] as String,
    target: row['target_id'] as String,
    key: row['request_key'] as String,
    kind: IntentKind.values.byName(row['kind'] as String),
    resource: row['resource'] as String,
    expectedRevision: row['expected'] as int,
    payloadDigest: digest(row['box'] as String),
    expiresAt: row['expires_at'] as int,
  );

  static bool _task(IntentKind kind) =>
      kind == IntentKind.create || kind == IntentKind.followup;
  static int _number(Object? n) {
    if (n is! int || n < 0 || n > 9007199254740991) {
      fail(400, 'invalid_request');
    }
    return n;
  }

  static String _box(_Map data) {
    final text = string(data, 'box', max: 24576);
    try {
      if (text.length < 40 ||
          text.length % 4 != 0 ||
          !RegExp(r'^[a-zA-Z0-9+/]+={0,2}$').hasMatch(text) ||
          base64.encode(base64.decode(text)) != text) {
        fail(400, 'invalid_box');
      }
      return text;
    } on FormatException {
      fail(400, 'invalid_box');
    }
  }

  static void _exact(_Map data, Set<String> fields) {
    if (data.length != fields.length + 2 ||
        !data.keys.toSet().containsAll({'grantId', 'v', ...fields})) {
      fail(400, 'invalid_request');
    }
  }
}
