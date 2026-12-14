import 'dart:math';
import 'package:shelf/shelf.dart';

import 'api.dart';
import 'auth.dart';
import 'events.dart';
import 'grants.dart';
import 'secrets.dart';
import 'store.dart';

typedef ServiceGrant = ({
  String deviceId,
  String viewerId,
  String grantId,
  String scope,
  int expiresAt,
});

/// Child grants of the exact viewer + computer pairing. The viewer issues a
/// one-use challenge to enter on the paired Bridge. Service tokens are neither
/// account credentials nor valid for publishing v1 presence.
final class CodeawServices {
  CodeawServices(
    this.store,
    this.auth,
    this.grants,
    this.events, {
    this.enabled = const {},
  });
  final Store store;
  final Auth auth;
  final Grants grants;
  final EventHub events;
  final Set<String> enabled;

  static String bearer(Request request) {
    final value = request.headers['authorization'] ?? '';
    return value.startsWith('Bearer ') ? value.substring(7) : '';
  }

  static const _join = '''
    FROM codeaw_services s JOIN codeaw_devices c ON c.id=s.device_id
    JOIN devices d ON d.id=c.viewer_id JOIN users u ON u.id=d.user_id
    WHERE c.expires_at>? AND s.expires_at>? AND d.revoked=0 AND u.disabled=0
  ''';

  ServiceGrant _resolve(String where, List<String> args, String scope) {
    if (!enabled.contains(scope)) fail(404, 'not_found');
    final t = now();
    final rows = store.db.select(
      'SELECT s.*,c.viewer_id $_join AND s.scope=? AND $where',
      [t, t, scope, ...args],
    );
    if (rows.isEmpty) fail(403, 'scope_denied');
    final row = rows.single;
    return (
      deviceId: row['device_id'] as String,
      viewerId: row['viewer_id'] as String,
      grantId: row['id'] as String,
      scope: scope,
      expiresAt: row['expires_at'] as int,
    );
  }

  ServiceGrant viewer(String token, String deviceId, String scope) =>
      _resolve('c.viewer_id=? AND c.id=?', [_viewer(token), deviceId], scope);

  ServiceGrant publisher(String token, String scope) {
    if (!token.startsWith('codsvc_')) fail(401, 'unauthorized');
    return _resolve('s.token_hash=?', [digest(token)], scope);
  }

  String _viewer(String token) {
    final d = store.deviceForToken(token);
    if (d == null || d.user.disabled) fail(401, 'unauthorized');
    return d.id;
  }

  Map<String, Object?> _pair(String clause, List<String> args) {
    final rows = store.db.select(
      'SELECT c.* FROM codeaw_devices c '
      'JOIN devices d ON d.id=c.viewer_id JOIN users u ON u.id=d.user_id '
      'WHERE c.expires_at>? AND d.revoked=0 AND u.disabled=0 AND $clause',
      [now(), ...args],
    );
    if (rows.isEmpty) fail(404, 'not_found');
    return rows.single;
  }

  void wake(String viewerId) =>
      events.publish('codeaw:$viewerId', 'codeaw', {'v': 1});

  String _scope(Map<String, Object?> data, {bool claim = false}) {
    if (data['v'] is! int ||
        data['v'] != 1 ||
        data.length != (claim ? 3 : 2) ||
        (claim && !data.containsKey('code'))) {
      fail(400, 'invalid_request');
    }
    final scope = string(data, 'scope', max: 48);
    if (!enabled.contains(scope)) fail(403, 'scope_denied');
    return scope;
  }

  void _delete(String grantId, String viewerId) {
    store.db.execute('DELETE FROM codeaw_services WHERE id=?', [grantId]);
    if (store.db.updatedRows != 1) fail(404, 'not_found');
    wake(viewerId);
  }

  Future<Response> route(Request request) async {
    if (request.url.hasQuery) fail(404, 'not_found');
    final token = bearer(request);
    final parts = request.url.pathSegments;
    final method = request.method;
    final db = store.db;
    db.execute('DELETE FROM codeaw_services WHERE expires_at<=?', [now()]);
    if (parts[2] == 'self') {
      if (parts.length != 5) fail(404, 'not_found');
      if (method == 'DELETE') {
        if (!token.startsWith('codsvc_')) fail(401, 'unauthorized');
        final rows = db.select(
          'SELECT s.id,c.viewer_id $_join AND s.token_hash=? AND s.id=?',
          [now(), now(), digest(token), parts[4]],
        );
        if (rows.isEmpty) fail(404, 'not_found');
        _delete(parts[4], rows.single['viewer_id'] as String);
        return json({'v': 1, 'ok': true});
      }
      if (method != 'POST' || parts[4] != 'claim') fail(404, 'not_found');
      if (!token.startsWith('codeaw_')) fail(401, 'unauthorized');
      auth.limiter.check('svc:claim:${auth.address(request)}', limit: 20);
      final data = await body(request, max: 512);
      final scope = _scope(data, claim: true);
      final pc = _pair('c.token_hash=?', [digest(token)]);
      final deviceId = pc['id'] as String;
      final owner = pc['viewer_id'] as String;
      final code = normalizeCode(string(data, 'code', max: 24));
      final proof = grants.get(
        'connected-service',
        'svc:$deviceId:$scope:$code',
        consume: true,
      );
      if (proof == null ||
          proof['viewer'] != owner ||
          proof['deviceId'] != deviceId ||
          proof['scope'] != scope) {
        fail(400, 'invalid_code');
      }
      final secret = 'codsvc_${randomToken()}';
      final id = newId();
      final expires = min<int>(
        pc['expires_at'] as int,
        now() + const Duration(days: 1).inMilliseconds,
      );
      db.execute(
        'INSERT INTO codeaw_services(id,device_id,scope,token_hash,expires_at) '
        'VALUES(?,?,?,?,?) ON CONFLICT(device_id,scope) DO NOTHING',
        [id, deviceId, scope, digest(secret), expires],
      );
      if (db.updatedRows != 1) fail(409, 'revoke_existing_grant');
      wake(owner);
      return json({
        'v': 1,
        'deviceId': deviceId,
        'grantId': id,
        'scope': scope,
        'token': secret,
        'expiresAt': expires,
      });
    }
    if (parts[2] != 'devices' || (parts.length != 5 && parts.length != 6)) {
      fail(404, 'not_found');
    }
    final deviceId = parts[3];
    final owner = _viewer(token);
    final pc = _pair('c.id=? AND c.viewer_id=?', [deviceId, owner]);
    if (method == 'DELETE' && parts.length == 6) {
      final rows = db.select(
        'SELECT id FROM codeaw_services WHERE id=? AND device_id=?',
        [parts[5], deviceId],
      );
      if (rows.isEmpty) fail(404, 'not_found');
      _delete(parts[5], owner);
      return json({'v': 1, 'ok': true});
    }
    if (parts.length != 5) fail(404, 'not_found');
    if (method == 'GET') {
      return json({
        'v': 1,
        'available': [
          for (final scope in enabled)
            if (scope != 'artifacts:share' || pc['share_runs'] == 1) scope,
        ],
        'services': [
          for (final row in db.select(
            'SELECT id,scope,expires_at FROM codeaw_services WHERE device_id=? AND expires_at>?',
            [deviceId, now()],
          ))
            {
              'grantId': row['id'],
              'scope': row['scope'],
              'expiresAt': row['expires_at'],
            },
        ],
      });
    }
    if (method != 'POST') fail(404, 'not_found');
    auth.limiter.check('svc:issue:$owner', limit: 20);
    final data = await body(request, max: 512);
    final scope = _scope(data);
    final current = _pair('c.id=? AND c.viewer_id=?', [
      deviceId,
      _viewer(token),
    ]);
    if (scope == 'artifacts:share' && current['share_runs'] != 1) {
      fail(403, 'scope_denied');
    }
    if (db.select(
      'SELECT 1 FROM codeaw_services WHERE device_id=? AND scope=?',
      [deviceId, scope],
    ).isNotEmpty) {
      fail(409, 'revoke_existing_grant');
    }
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rand = Random.secure();
    final code = List.generate(
      12,
      (_) => alphabet[rand.nextInt(alphabet.length)],
    ).join();
    const lifetime = Duration(minutes: 5);
    db.execute(
      "DELETE FROM grants WHERE kind='connected-service' AND json_extract(data,'\$.deviceId')=? AND json_extract(data,'\$.scope')=?",
      [deviceId, scope],
    );
    grants.create(
      'connected-service',
      {'deviceId': deviceId, 'viewer': owner, 'scope': scope},
      lifetime: lifetime,
      token: 'svc:$deviceId:$scope:$code',
    );
    return json({
      'v': 1,
      'code':
          '${code.substring(0, 4)}-${code.substring(4, 8)}-${code.substring(8)}',
      'expiresAt': min<int>(
        current['expires_at'] as int,
        now() + lifetime.inMilliseconds,
      ),
    });
  }
}
