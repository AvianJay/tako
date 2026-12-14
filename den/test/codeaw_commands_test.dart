import 'dart:convert';
import 'package:sqlite3/sqlite3.dart';
import 'package:tako_den/src/schema.dart';
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';
import 'support.dart';

const root = 'v1/codeaw';
const createKey = '81c8c940-122b-4b5f-8293-d40cbd1cf818';
const alias = 'de66168a-b158-4282-be52-e3c08bb19eb5';
const scope = 'commands:execute';
String box(int n) => base64.encode(List.filled(64, n));

void main() {
  test(
    'a services-only v5 DB upgrades to v9 without replacing the pairing or grant tables',
    () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      for (final schema in [schemaV1, schemaV2, schemaV3, schemaV4, schemaV5]) {
        db.execute(schema);
      }
      db.execute('PRAGMA user_version = 5');
      migrate(db);
      migrate(db);
      expect(db.select('PRAGMA user_version').single.values.first, 9);
      expect(db.select('SELECT * FROM codeaw_commands'), isEmpty);
      expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    },
  );
  late Harness h;
  late String viewer, other, pair, device, grant, bridge, base;
  late Map<String, Object?> req;
  Future<void> setup({bool commands = true}) async {
    h = Harness(
      config: DenConfig(
        codeawReadOnly: true,
        codeawCommands: commands,
        codeawArtifacts: true,
      ),
    );
    addTearDown(h.close);
    viewer = h.adminToken!;
    other = h.token(h.adminUser!);
    final code = await h.jsonCall(
      'POST',
      '$root/codes',
      token: viewer,
      data: {'v': 1, 'name': 'Lab', 'shareRuns': true},
    );
    final claim = await h.jsonCall(
      'POST',
      '$root/claim',
      data: {'v': 1, 'code': code['code']},
    );
    pair = claim['token'] as String;
    device = claim['deviceId'] as String;
    base = '$root/devices/$device';
  }

  Future<String> issue([String s = scope]) async =>
      (await h.jsonCall(
            'POST',
            '$base/services',
            token: viewer,
            data: {'v': 1, 'scope': s},
          ))['code']
          as String;
  Future<Map<String, Object?>> claim(String code, [String s = scope]) async =>
      h.jsonCall(
        'POST',
        '$root/self/services/claim',
        token: pair,
        data: {'v': 1, 'scope': s, 'code': code},
      );
  Future<void> paired() async {
    await setup();
    final code = await issue();
    final g = await claim(code);
    grant = g['grantId'] as String;
    bridge = g['token'] as String;
    req = {
      'v': 1,
      'grantId': grant,
      'kind': 'create',
      'resource': 'personal',
      'expectedRevision': 0,
      'key': createKey,
      'expiresAt': DateTime.now().millisecondsSinceEpoch + 90000,
      'box': box(1),
    };
    await h.expectError(
      'POST',
      '$root/self/services/claim',
      400,
      'invalid_code',
      token: pair,
      data: {'v': 1, 'scope': scope, 'code': code},
    );
  }

  Future<Map<String, Object?>> send([Map<String, Object?>? data]) =>
      h.jsonCall('POST', '$base/commands', token: viewer, data: data ?? req);
  Future<Map<String, Object?>> receive() => h.jsonCall(
    'POST',
    '$root/self/commands/$createKey/receive',
    token: bridge,
    data: {'v': 1, 'grantId': grant},
  );
  Future<Map<String, Object?>> ack() => h.jsonCall(
    'PUT',
    '$root/self/commands/$createKey/ack',
    token: bridge,
    data: {'v': 1, 'grantId': grant, 'revision': 2, 'runId': alias},
  );
  test(
    'old pairing and either service alone cannot enable remote work',
    () async {
      await setup(commands: false);
      await h.expectError(
        'POST',
        '$base/services',
        403,
        'scope_denied',
        token: viewer,
        data: {'v': 1, 'scope': scope},
      );
      await h.expectError(
        'GET',
        '$base/commands',
        404,
        'not_found',
        token: viewer,
      );
    },
  );
  test(
    'wrong session, read-only and artifact credentials fail closed',
    () async {
      await paired();
      await h.expectError(
        'GET',
        '$base/services',
        404,
        'not_found',
        token: other,
      );
      await h.expectError(
        'GET',
        '$base/commands',
        403,
        'scope_denied',
        token: other,
      );
      await h.expectError(
        'GET',
        '$root/self/commands',
        401,
        'unauthorized',
        token: pair,
      );
      await h.expectError(
        'POST',
        '$base/commands',
        400,
        'invalid_box',
        token: viewer,
        data: {...req, 'box': 'A' * 41},
      );
      final artifact = await claim(
        await issue('artifacts:share'),
        'artifacts:share',
      );
      await h.expectError(
        'GET',
        '$root/self/commands',
        403,
        'scope_denied',
        token: artifact['token'] as String,
      );
      await h.expectError(
        'GET',
        '$root/devices',
        401,
        'unauthorized',
        token: bridge,
      );
      await h.expectError(
        'POST',
        '$base/commands',
        400,
        'invalid_intent',
        token: viewer,
        data: {...req, 'resource': 'codex'},
      );
      await h.expectError(
        'POST',
        '$base/commands',
        409,
        'stale_run',
        token: viewer,
        data: {
          ...req,
          'kind': 'cancel',
          'resource': alias,
          'expectedRevision': 2,
        },
      );
      await h.expectError(
        'POST',
        '$base/commands',
        400,
        'invalid_request',
        token: viewer,
        data: {...req, 'prompt': 'leaked'},
      );
    },
  );
  test(
    'same intent, offline delivery, durable receive and distinct execution status',
    () async {
      await paired();
      expect((await send())['delivery'], 'pending');
      expect((await send())['delivery'], 'pending');
      await h.expectError(
        'POST',
        '$base/commands',
        409,
        'idempotency_conflict',
        token: viewer,
        data: {...req, 'box': box(2)},
      );
      expect((await receive())['delivery'], 'delivered');
      expect((await receive())['deliveryRevision'], 2);
      expect((await ack())['delivery'], 'accepted');
      expect((await ack())['delivery'], 'accepted');
      final state = {
        'v': 1,
        'grantId': grant,
        'runId': alias,
        'state': 'waiting',
        'revision': 3,
        'box': box(3),
      };
      await h.jsonCall(
        'PUT',
        '$root/self/commands/$createKey/progress',
        token: bridge,
        data: state,
      );
      await h.expectError(
        'PUT',
        '$root/self/commands/$createKey/progress',
        409,
        'stale_run',
        token: bridge,
        data: {...state, 'revision': 2},
      );
      final viewerData = await h.jsonCall(
        'GET',
        '$base/commands',
        token: viewer,
      );
      expect(viewerData['observedAt'], isA<int>());
      expect(
        viewerData['observedAt'] as int,
        lessThanOrEqualTo(DateTime.now().millisecondsSinceEpoch),
      );
      expect(jsonEncode(viewerData), isNot(contains(box(1))));
      expect(jsonEncode(viewerData), contains(box(3)));
      final action = {
        ...req,
        'key': alias,
        'kind': 'approve',
        'resource': alias,
        'expectedRevision': 3,
      };
      expect((await send(action))['delivery'], 'pending');
      await h.jsonCall('DELETE', '$base/services/$grant', token: viewer);
      expect(h.store.db.select('SELECT * FROM codeaw_commands'), isEmpty);
      expect(h.store.db.select('SELECT * FROM codeaw_delivery'), isEmpty);
      await h.expectError(
        'GET',
        '$root/self/commands',
        403,
        'scope_denied',
        token: bridge,
      );
      await h.expectError(
        'GET',
        '$base/commands',
        403,
        'scope_denied',
        token: viewer,
      );
    },
  );
  test(
    'withdrawal wins before a lease, expiry rejects and pair revoke kills all grants',
    () async {
      await paired();
      await h.expectError(
        'POST',
        '$base/commands',
        400,
        'invalid_intent',
        token: viewer,
        data: {...req, 'expiresAt': 1},
      );
      await send();
      await h.jsonCall(
        'POST',
        '$base/commands/$createKey/withdraw',
        token: viewer,
        data: {'v': 1, 'grantId': grant},
      );
      await h.expectError(
        'POST',
        '$root/self/commands/$createKey/receive',
        409,
        'stale_delivery',
        token: bridge,
        data: {'v': 1, 'grantId': grant},
      );
      await h.jsonCall('DELETE', base, token: viewer);
      expect(h.store.db.select('SELECT * FROM codeaw_services'), isEmpty);
      expect(h.store.db.select('SELECT * FROM codeaw_commands'), isEmpty);
    },
  );
}
