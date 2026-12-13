import 'dart:convert';

import 'api.dart';
import 'secrets.dart';
import 'store.dart';

/// Phase 3C persistence primitive. No HTTP endpoint, subscriptions, execution
/// adapter or production caller. A read-only pairing is NOT a command grant.
/// The future transport must supply a separately authenticated principal and
/// a synchronous permission check on enqueue, re-delivery and acknowledgement.
enum IntentKind { create, pause, resume, cancel, approve, answer }

enum DeliveryState {
  pending,
  delivered,
  accepted,
  rejected,
  expired,
  revoked,
  withdrawn,
}

typedef Delivery = ({
  String id,
  DeliveryState state,
  int revision,
  String? runAlias,
});

typedef DeliveryIntent = ({
  String viewer,
  String target,
  String key,
  IntentKind kind,
  String resource,
  int expectedRevision,
  String payloadDigest,
  int expiresAt,
});

final _opaque = RegExp(r'^[a-zA-Z0-9_-]{16,96}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');

/// Only hashes and opaque references enter this journal. It is not a prompt,
/// answer or file store. 'accepted' acknowledges a hand-off, not execution
/// success, an allowed tool call or a confirmed stop.
final class CodeawDelivery {
  CodeawDelivery(this.store, {this.permit, int Function()? clock})
    : _now = clock ?? now;
  final int Function() _now;
  final Store store;
  final bool Function(DeliveryIntent)? permit;

  Delivery enqueue(DeliveryIntent intent) {
    final time = _now();
    final sensitive =
        intent.kind == IntentKind.approve || intent.kind == IntentKind.answer;
    final limit = sensitive
        ? const Duration(minutes: 2)
        : const Duration(minutes: 10);
    if (!_opaque.hasMatch(intent.key) ||
        !_digest.hasMatch(intent.payloadDigest) ||
        intent.expiresAt <= time ||
        intent.expiresAt - time > limit.inMilliseconds ||
        (intent.kind == IntentKind.create
            ? !const {
                    'personal',
                    'codex',
                    'claude',
                  }.contains(intent.resource) ||
                  intent.expectedRevision != 0
            : !_opaque.hasMatch(intent.resource) ||
                  intent.expectedRevision <= 0)) {
      fail(400, 'invalid_intent');
    }
    _requireGrant(intent);
    final fingerprint = _fingerprint(intent);
    final rows = store.db.select(
      'INSERT INTO codeaw_delivery (id,viewer_id,target_id,request_key,fingerprint,expires_at) '
      'VALUES(?,?,?,?,?,?) ON CONFLICT(viewer_id,target_id,request_key) DO NOTHING RETURNING *',
      [
        newId(),
        intent.viewer,
        intent.target,
        intent.key,
        fingerprint,
        intent.expiresAt,
      ],
    );
    if (rows.isNotEmpty) return _delivery(rows.single);
    return status(intent);
  }

  /// Retrying delivery never changes the idempotency key or allocates a
  /// second delivery. A subsequently revoked or expired item is never leased.
  Delivery receive(DeliveryIntent intent) {
    final current = status(intent);
    if (current.state == DeliveryState.delivered) return current;
    return _move(
      intent,
      current,
      DeliveryState.pending,
      DeliveryState.delivered,
    );
  }

  Delivery withdraw(DeliveryIntent intent) => _move(
    intent,
    status(intent),
    DeliveryState.pending,
    DeliveryState.withdrawn,
  );

  Delivery acknowledge(
    DeliveryIntent intent, {
    required int revision,
    String? ownerRunAlias,
  }) {
    if (ownerRunAlias != null && !_opaque.hasMatch(ownerRunAlias)) {
      fail(400, 'invalid_ack');
    }
    final current = status(intent);
    final next = ownerRunAlias == null
        ? DeliveryState.rejected
        : DeliveryState.accepted;
    if (current.state == next &&
        current.runAlias == ownerRunAlias &&
        current.revision == revision + 1) {
      return current;
    }
    if (current.revision != revision) fail(409, 'stale_delivery');
    return _move(intent, current, DeliveryState.delivered, next, ownerRunAlias);
  }

  Delivery status(DeliveryIntent intent) {
    if (permit == null) fail(403, 'command_not_authorized');
    final rows = store.db.select(
      'SELECT * FROM codeaw_delivery WHERE viewer_id=? AND target_id=? AND request_key=?',
      [intent.viewer, intent.target, intent.key],
    );
    if (rows.isEmpty) fail(404, 'not_found');
    final row = rows.single;
    if (row['fingerprint'] != _fingerprint(intent)) {
      fail(409, 'idempotency_conflict');
    }
    final result = _delivery(row);
    if (result.state == DeliveryState.pending ||
        result.state == DeliveryState.delivered) {
      final expired = intent.expiresAt <= _now();
      if (expired || !_allowed(intent)) {
        final terminal = expired
            ? DeliveryState.expired
            : DeliveryState.revoked;
        store.db.execute(
          'UPDATE codeaw_delivery SET state=?,revision=revision+1 WHERE id=? AND revision=? AND state=?',
          [terminal.name, result.id, result.revision, result.state.name],
        );
        if (store.db.updatedRows != 1) fail(409, 'stale_delivery');
        return (
          id: result.id,
          state: terminal,
          revision: result.revision + 1,
          runAlias: null,
        );
      }
    }
    if (result.state == DeliveryState.accepted ||
        result.state == DeliveryState.rejected) {
      _requireGrant(intent);
    }
    return result;
  }

  Delivery _move(
    DeliveryIntent i,
    Delivery from,
    DeliveryState expected,
    DeliveryState to, [
    String? alias,
  ]) {
    if (from.state != expected) fail(409, 'stale_delivery');
    _requireGrant(i);
    final rows = store.db.select(
      'UPDATE codeaw_delivery SET state=?,revision=revision+1,run_alias=? '
      'WHERE id=? AND viewer_id=? AND target_id=? AND fingerprint=? AND state=? AND revision=? '
      'AND expires_at>? RETURNING *',
      [
        to.name,
        alias,
        from.id,
        i.viewer,
        i.target,
        _fingerprint(i),
        expected.name,
        from.revision,
        _now(),
      ],
    );
    if (rows.isEmpty) fail(409, 'stale_delivery');
    return _delivery(rows.single);
  }

  bool _allowed(DeliveryIntent intent) =>
      permit?.call(intent) == true &&
      store.activeDevice(intent.viewer) &&
      store.db.select(
        'SELECT 1 FROM codeaw_devices WHERE id=? AND viewer_id=? AND expires_at>?',
        [intent.target, intent.viewer, _now()],
      ).isNotEmpty;

  void _requireGrant(DeliveryIntent intent) {
    if (!_allowed(intent)) fail(403, 'command_not_authorized');
  }

  static String _fingerprint(DeliveryIntent i) => digest(
    jsonEncode([
      i.viewer,
      i.target,
      i.key,
      i.kind.name,
      i.resource,
      i.expectedRevision,
      i.payloadDigest,
      i.expiresAt,
    ]),
  );

  static Delivery _delivery(Map<String, Object?> row) => (
    id: row['id'] as String,
    state: DeliveryState.values.byName(row['state'] as String),
    revision: row['revision'] as int,
    runAlias: row['run_alias'] as String?,
  );
}
