import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tako_den/src/schema.dart';
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

import 'support.dart';

const root = 'v1/codeaw';
const alias = '2f317335-be90-4169-9dfb-e0f7cb7c4c26';
const fixture = {
  'id': alias,
  'kind': 'interactive',
  'state': 'running',
  'revision': 2,
  'attempt': 1,
  'createdAt': 100,
  'updatedAt': 200,
};

Map<String, Object?> snapshot({
  int selection = 1,
  List<Object> runs = const [fixture],
}) => {
  'v': 1,
  'selection': selection,
  'agents': ['personal', 'codex'],
  'runs': runs,
};

void main() {
  test(
    'v3 upgrades in place; no Connected surface is enabled by default',
    () async {
      final db = sqlite3.openInMemory();
      db.execute(schemaV1);
      db.execute(schemaV2);
      db.execute(schemaV3);
      db.execute('PRAGMA user_version=3');
      db.execute(
        "INSERT INTO users(id,username,password_hash,created_at) VALUES('one','first','',1)",
      );
      final h = Harness(database: Store(db), admin: false);
      addTearDown(h.close);
      expect(h.store.userById('one')?.username, 'first');
      expect(
        (await h.jsonCall('GET', 'v1/info'))['features'],
        isNot(contains('codeaw-readonly-v1')),
      );
      await h.expectError('POST', '$root/claim', 404, 'not_found');
      expect(
        DenConfig.load(
          environment: {'TAKO_CODEAW_READ_ONLY': 'true'},
        ).codeawReadOnly,
        isTrue,
      );
      expect(
        DenConfig.load(
          environment: {'TAKO_CODEAW_READ_ONLY': 'undefined'},
        ).codeawReadOnly,
        isFalse,
      );
    },
  );

  group('Codeaw read-only v1', () {
    late Harness h;
    late String viewer;
    late String sibling;
    late String other;
    late String token;
    late String id;
    setUp(() {
      h = Harness(config: const DenConfig(codeawReadOnly: true));
      viewer = h.adminToken!;
      sibling = h.token(h.adminUser!);
      other = h.token(h.addUser('other'));
    });
    tearDown(() => h.close());

    Future<String> code({bool runs = true}) async =>
        (await h.jsonCall(
              'POST',
              '$root/codes',
              token: viewer,
              data: {'v': 1, 'name': 'My laptop', 'shareRuns': runs},
            ))['code']
            as String;

    Future<void> pair({bool runs = true}) async {
      final grant = await h.jsonCall(
        'POST',
        '$root/claim',
        data: {
          'v': 1,
          'code': await code(runs: runs),
        },
      );
      token = grant['token'] as String;
      id = grant['deviceId'] as String;
      expect(grant['scopes'], ['presence:publish', if (runs) 'runs:publish']);
      expect(
        grant.keys,
        unorderedEquals(['v', 'token', 'deviceId', 'expiresAt', 'scopes']),
      );
    }

    Future<void> send([Map<String, Object?>? data]) async {
      await h.jsonCall(
        'PUT',
        '$root/self',
        token: token,
        data: data ?? snapshot(),
      );
    }

    Future<List> devices([String? account]) async =>
        (await h.jsonCall(
              'GET',
              '$root/devices',
              token: account ?? viewer,
            ))['devices']
            as List;
    Future<void> missing(String account) => h.expectError(
      'GET',
      '$root/devices/$id/runs/$alias',
      404,
      'not_found',
      token: account,
    );

    test(
      'waiting categories clear once resolved; no approval body is accepted',
      () async {
        await pair();
        await send(
          snapshot(
            runs: [
              {...fixture, 'state': 'waiting', 'attention': 'approval'},
            ],
          ),
        );
        final row = (await devices()).single as Map;
        expect(((row['runs'] as List).single as Map)['attention'], 'approval');
        await h.expectError(
          'PUT',
          '$root/self',
          400,
          'invalid_request',
          token: token,
          data: snapshot(
            runs: [
              {...fixture, 'state': 'waiting', 'attention': 'PRIVATE'},
            ],
          ),
        );
        await h.expectError(
          'PUT',
          '$root/self',
          400,
          'invalid_request',
          token: token,
          data: snapshot(
            runs: [
              {...fixture, 'state': 'completed', 'attention': 'approval'},
            ],
          ),
        );
        await send(
          snapshot(
            runs: [
              {...fixture, 'revision': 3, 'state': 'completed'},
            ],
          ),
        );
        final resolved = (await devices()).single as Map;
        expect(
          ((resolved['runs'] as List).single as Map).containsKey('attention'),
          isFalse,
        );
      },
    );

    test(
      'one-time grant, isolated from account pairing; version negotiated before consumption',
      () async {
        final value = await code();
        await h.expectError(
          'POST',
          'v1/pair/claim',
          400,
          'invalid_code',
          data: {'code': value},
        );
        await h.expectError(
          'POST',
          '$root/claim',
          400,
          'unsupported_version',
          data: {'v': 2, 'code': value},
        );
        final attempts = await Future.wait(
          List.generate(
            2,
            (_) => h.call('POST', '$root/claim', data: {'v': 1, 'code': value}),
          ),
        );
        expect(attempts.map((r) => r.statusCode), unorderedEquals([200, 400]));
        expect(h.store.db.select('SELECT * FROM codeaw_devices'), hasLength(1));
        final next = await code();
        h.store.db.execute(
          "UPDATE grants SET expires_at=0 WHERE kind='codeaw-v1'",
        );
        await h.expectError(
          'POST',
          '$root/claim',
          400,
          'invalid_code',
          data: {'v': 1, 'code': next},
        );
      },
    );

    test(
      'publisher is not an account even if paired by an admin, no gateway / blob / sync / relay',
      () async {
        await pair();
        expect(h.store.deviceForToken(token), isNull);
        expect(
          h.store.db
              .select('SELECT token_hash FROM codeaw_devices')
              .single['token_hash'],
          isNot(token),
        );
        for (final path in [
          'v1/me',
          'v1/devices',
          'v1/models',
          'v1/connectors',
          'v1/events',
          'v1/sync/pull',
          'v1/blobs/abc',
          'v1/runs',
          'v1/admin/users',
          '$root/devices',
          '$root/events',
        ]) {
          expect(
            (await h.call('GET', path, token: token)).statusCode,
            401,
            reason: path,
          );
        }
        for (final path in [
          'v1/pair/codes',
          'v1/devices',
          'v1/sync/push',
          'v1/chat/completions',
          'v1/runs',
          '$root/codes',
          '$root/commands',
        ]) {
          expect(
            (await h.call('POST', path, token: token)).statusCode,
            401,
            reason: path,
          );
        }
        await h.expectError(
          'PUT',
          '$root/self',
          401,
          'unauthorized',
          token: viewer,
          data: snapshot(),
        );
        await h.expectError(
          'POST',
          '$root/commands',
          404,
          'not_found',
          token: viewer,
        );
        await h.jsonCall('GET', 'v1/me', token: viewer);
      },
    );

    test(
      'only the pairing Tako device can discover, fetch details or revoke',
      () async {
        await pair();
        expect(((await devices()).single as Map)['online'], isFalse);
        await send();
        final row = (await devices()).single as Map;
        expect(row['online'], isTrue);
        expect(row['agents'], ['codex', 'personal']);
        expect(row['runs'], [
          {
            'id': alias,
            'kind': 'interactive',
            'state': 'running',
            'revision': 2,
          },
        ]);
        expect(row.containsKey('token_hash'), isFalse);
        final detail = await h.jsonCall(
          'GET',
          '$root/devices/$id/runs/$alias',
          token: viewer,
        );
        expect(detail['run'], fixture);
        expect(h.store.currentSeq(h.adminUser!), 0);
        expect(h.store.db.select('SELECT * FROM records'), isEmpty);
        expect(h.store.db.select('SELECT * FROM runs'), isEmpty);
        for (final account in [other, sibling]) {
          expect(await devices(account), isEmpty);
          await missing(account);
          await h.expectError(
            'DELETE',
            '$root/devices/$id',
            404,
            'not_found',
            token: account,
          );
        }
        await h.jsonCall('DELETE', '$root/devices/$id', token: viewer);
        await h.expectError(
          'PUT',
          '$root/self',
          401,
          'unauthorized',
          token: token,
          data: snapshot(),
        );
        await missing(viewer);
      },
    );

    test(
      'presence grant cannot publish any runs, including in nested fields',
      () async {
        await pair(runs: false);
        await send(snapshot(runs: []));
        await h.expectError(
          'PUT',
          '$root/self',
          403,
          'scope_denied',
          token: token,
          data: snapshot(),
        );
        await h.expectError(
          'POST',
          '$root/self/withdraw',
          403,
          'scope_denied',
          token: token,
          data: {'v': 1, 'selection': 2, 'keep': []},
        );
        expect(((await devices()).single as Map)['runs'], isEmpty);
        await missing(viewer);
      },
    );

    test(
      'unknown fields, raw metadata, impossible states, duplicate IDs and oversized bundles fail atomically',
      () async {
        await pair();
        for (final data in [
          {...snapshot(), 'sessionId': 'opaque'},
          {
            ...snapshot(),
            'agents': ['terminal'],
          },
          {...snapshot(), 'selection': -1},
          snapshot(
            runs: [
              {...fixture, 'private': 'private-value'},
            ],
          ),
          snapshot(
            runs: [
              {...fixture, 'state': 'pretend'},
            ],
          ),
          snapshot(
            runs: [
              {...fixture, 'id': '/home/user'},
            ],
          ),
          snapshot(
            runs: [
              {...fixture, 'updatedAt': 99},
            ],
          ),
          snapshot(runs: [fixture, fixture]),
          snapshot(runs: List.filled(33, fixture)),
        ]) {
          await h.expectError(
            'PUT',
            '$root/self',
            400,
            'invalid_request',
            token: token,
            data: data,
          );
        }
        expect(
          h.store.db.select('SELECT runs FROM codeaw_devices').single['runs'],
          '{}',
        );
      },
    );

    test(
      'duplicates are idempotent; offline is not execution failure; delayed updates cannot revive terminal or withdrawn runs',
      () async {
        await pair();
        await send();
        final done = snapshot(
          runs: [
            {...fixture, 'revision': 3, 'state': 'completed'},
          ],
        );
        await send(done);
        await send(done);
        h.store.db.execute('UPDATE codeaw_devices SET last_seen_at=1');
        final row = (await devices()).single as Map;
        expect(row['online'], isFalse);
        expect(((row['runs'] as List).single as Map)['state'], 'completed');
        for (final revision in [2, 3, 4]) {
          await h.expectError(
            'PUT',
            '$root/self',
            409,
            'stale_run',
            token: token,
            data: snapshot(
              runs: [
                {...fixture, 'revision': revision},
              ],
            ),
          );
        }
        await h.jsonCall(
          'POST',
          '$root/self/withdraw',
          token: token,
          data: {'v': 1, 'selection': 2, 'keep': []},
        );
        await h.expectError(
          'PUT',
          '$root/self',
          409,
          'stale_selection',
          token: token,
          data: done,
        );
        await missing(viewer);
        await h.jsonCall('DELETE', '$root/self', token: token);
        expect(await devices(), isEmpty);
      },
    );

    test(
      'expiry and account disable invalidate both projection and pending pairing',
      () async {
        await pair();
        await send();
        h.store.db.execute('UPDATE codeaw_devices SET expires_at=1');
        await h.expectError(
          'PUT',
          '$root/self',
          401,
          'unauthorized',
          token: token,
          data: snapshot(),
        );
        expect(await devices(), isEmpty);
        await pair();
        final pending = await code();
        h.store.db.execute('UPDATE devices SET revoked=1 WHERE user_id=?', [
          h.adminUser!.id,
        ]);
        expect(h.store.db.select('SELECT * FROM codeaw_devices'), isEmpty);
        await h.expectError(
          'POST',
          '$root/claim',
          400,
          'invalid_code',
          data: {'v': 1, 'code': pending},
        );
        await h.expectError(
          'PUT',
          '$root/self',
          401,
          'unauthorized',
          token: token,
          data: snapshot(),
        );
      },
    );

    test(
      'rechecks after reading body; an in-flight PUT cannot commit after revocation',
      () async {
        await pair();
        final stream = StreamController<List<int>>();
        final request = h.server.handler(
          Request(
            'PUT',
            Uri.parse('https://den.test/$root/self'),
            headers: {'authorization': 'Bearer $token'},
            body: stream.stream,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await h.jsonCall('DELETE', '$root/devices/$id', token: viewer);
        stream.add(utf8.encode(jsonEncode(snapshot())));
        await stream.close();
        expect((await request).statusCode, 401);
        expect(await devices(), isEmpty);
      },
    );

    test(
      'only a wake hint on SSE, no duplicate wakes, logout closes active streams',
      () async {
        await pair();
        final response = await h.call('GET', '$root/events', token: viewer);
        final stream = StreamIterator(response.read().transform(utf8.decoder));
        expect(await stream.moveNext(), isTrue);
        expect(stream.current, startsWith(': connected'));
        await send();
        expect(await stream.moveNext(), isTrue);
        expect(stream.current, 'event: codeaw\ndata: {"v":1}\n\n');
        await send();
        await h.jsonCall('POST', 'v1/auth/logout', token: viewer);
        expect(
          await stream.moveNext().timeout(const Duration(seconds: 2)),
          isFalse,
        );
        await h.expectError(
          'PUT',
          '$root/self',
          401,
          'unauthorized',
          token: token,
          data: snapshot(),
        );
      },
    );
  });
}
