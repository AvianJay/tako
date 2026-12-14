import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

import 'support.dart';

const root = 'v1/codeaw';
const alias = '1f317335-be90-4169-9dfb-e0f7cb7c4c26';
const id = '2f317335-be90-4169-9dfb-e0f7cb7c4c26';
const publisher = '$root/self/artifacts';
final payload = utf8.encode('isolated report');
final digest = sha256.convert(payload).toString();

void main() {
  test('default-off, including on v1 deployments', () async {
    final h = Harness(config: const DenConfig(codeawReadOnly: true));
    addTearDown(h.close);
    expect(
      (await h.jsonCall('GET', 'v1/info'))['features'],
      isNot(contains('codeaw-artifacts-v1')),
    );
    expect(
      (await h.call('GET', '$publisher/pending', asAdmin: true)).statusCode,
      404,
    );
  });
  group('Paired artifacts', () {
    late Harness h;
    late String viewer, sibling, device, pc, token, grant, base;
    late Map<String, Object?> info, demand;
    setUp(() async {
      h = Harness(
        config: const DenConfig(
          codeawReadOnly: true,
          codeawArtifacts: true,
          codeawCommands: true,
        ),
      );
      viewer = h.adminToken!;
      sibling = h.token(h.adminUser!);
      final pair = await h.jsonCall(
        'POST',
        '$root/codes',
        token: viewer,
        data: {'v': 1, 'name': 'PC', 'shareRuns': true},
      );
      final claimed = await h.jsonCall(
        'POST',
        '$root/claim',
        data: {'v': 1, 'code': pair['code']},
      );
      pc = claimed['token'] as String;
      device = claimed['deviceId'] as String;
      base = '$root/devices/$device/artifacts';
      await h.jsonCall(
        'PUT',
        '$root/self',
        token: pc,
        data: {
          'v': 1,
          'selection': 1,
          'agents': ['personal'],
          'runs': [
            {
              'id': alias,
              'kind': 'interactive',
              'state': 'completed',
              'revision': 3,
              'attempt': 1,
              'createdAt': 1,
              'updatedAt': 2,
            },
          ],
        },
      );
      final code = await h.jsonCall(
        'POST',
        '$root/devices/$device/services',
        token: viewer,
        data: {'v': 1, 'scope': 'artifacts:share'},
      );
      final auth = await h.jsonCall(
        'POST',
        '$root/self/services/claim',
        token: pc,
        data: {'v': 1, 'scope': 'artifacts:share', 'code': code['code']},
      );
      token = auth['token'] as String;
      grant = auth['grantId'] as String;
      info = {
        'v': 1,
        'artifactId': id,
        'runId': alias,
        'name': 'report.md',
        'size': payload.length,
        'sha256': digest,
        'expiresAt': DateTime.now().millisecondsSinceEpoch + 3600000,
      };
      demand = {'v': 1, 'runId': alias, 'grantId': grant, 'sha256': digest};
    });
    tearDown(() => h.close());
    Future<void> offer() async {
      await h.jsonCall('PUT', '$publisher/$id', token: token, data: info);
    }

    Future<List<Object?>> list() async =>
        (await h.jsonCall('GET', base, token: viewer))['artifacts']
            as List<Object?>;
    Future<List<Object?>> pending() async =>
        (await h.jsonCall(
              'GET',
              '$publisher/pending',
              token: token,
            ))['requests']
            as List<Object?>;
    Future<Response> download() =>
        h.call('POST', '$base/$id/download', token: viewer, data: demand);
    Future<String> nonce() async {
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
        final result = await pending();
        if (result.isNotEmpty) {
          final row = result.single as Map<String, Object?>;
          expect(row['artifactId'], id);
          return row['requestId'] as String;
        }
      }
      throw StateError('no request');
    }

    Future<Response> upload(String key, Object data) async => h.server.handler(
      Request(
        'PUT',
        Uri.parse('https://den.test/$publisher/$id/content/$key'),
        headers: {
          'authorization': 'Bearer $token',
          'content-type': 'application/octet-stream',
          'content-length': '${payload.length}',
        },
        body: data,
      ),
    );

    test(
      'only the exact viewer and correct service can read or publish; no general blob access',
      () async {
        await h.expectError(
          'PUT',
          '$publisher/$id',
          401,
          'unauthorized',
          token: pc,
          data: info,
        );
        await h.expectError('GET', base, 403, 'scope_denied', token: sibling);
        final code = await h.jsonCall(
          'POST',
          '$root/devices/$device/services',
          token: viewer,
          data: {'v': 1, 'scope': 'commands:execute'},
        );
        final command = await h.jsonCall(
          'POST',
          '$root/self/services/claim',
          token: pc,
          data: {'v': 1, 'scope': 'commands:execute', 'code': code['code']},
        );
        await h.expectError(
          'PUT',
          '$publisher/$id',
          403,
          'scope_denied',
          token: command['token'] as String,
          data: info,
        );
        await offer();
        expect(await list(), [info]);
        expect(await pending(), isEmpty);
        expect(
          (await h.call('GET', 'v1/blobs/$digest', token: token)).statusCode,
          401,
        );
        expect(
          (await h.call('GET', 'v1/blobs/$digest', token: viewer)).statusCode,
          404,
        );
        expect(
          (await h.call(
            'POST',
            '$base/$id/download',
            token: sibling,
            data: demand,
          )).statusCode,
          403,
        );
        expect(
          (await h.call(
            'POST',
            '$base/$id/download',
            token: viewer,
            data: {...demand, 'grantId': 'other'},
          )).statusCode,
          404,
        );
        expect(
          (await h.call(
            'POST',
            '$base/$id/download',
            token: viewer,
            data: {...demand, 'sha256': 'changed'},
          )).statusCode,
          404,
        );
      },
    );
    test(
      'malformed, expired, oversized, private-path, unshared or changed offer rejected',
      () async {
        for (final patch in [
          {'v': 1.0},
          {'expiresAt': 1},
          {'size': 8388609},
          {'name': '../report.md'},
          {'name': 'file.exe'},
          {'name': 'report\u202etxt.md'},
          {'path': 'private'},
          {'sha256': 'x'},
          {'name': r'C:\file.md'},
        ]) {
          expect(
            (await h.call(
              'PUT',
              '$publisher/$id',
              token: token,
              data: {...info, ...patch},
            )).statusCode,
            400,
          );
        }
        expect(
          (await h.call(
            'PUT',
            '$publisher/$id',
            token: token,
            data: {...info, 'runId': id},
          )).statusCode,
          404,
        );
        await offer();
        await offer();
        await h.expectError(
          'PUT',
          '$publisher/$id',
          409,
          'conflict',
          data: {...info, 'name': 'later.md'},
          token: token,
        );
        expect(await list(), [info]);
      },
    );
    test(
      'only an explicit download opens a one-use byte relay; no saved content',
      () async {
        await offer();
        expect((await upload('notrequested', payload)).statusCode, 404);
        final response = download();
        final request = await nonce();
        expect((await download()).statusCode, 429);
        expect((await upload('wrong', payload)).statusCode, 404);
        expect((await upload(request, payload)).statusCode, 200);
        final result = await response;
        expect(result.statusCode, 200);
        expect(result.headers['cache-control'], contains('no-store'));
        expect(await result.read().expand((x) => x).toList(), payload);
        expect((await upload(request, payload)).statusCode, 404);
        expect(await pending(), isEmpty);
        expect(h.store.db.select('SELECT * FROM blobs'), isEmpty);
        expect(h.store.db.select('SELECT * FROM records'), isEmpty);
      },
    );
    test('corruption never reaches viewer', () async {
      await offer();
      final response = download();
      final data = [...payload]..[0] = 0;
      expect((await upload(await nonce(), data)).statusCode, 400);
      expect((await response).statusCode, 504);
    });
    test(
      'withdrawal clears waiting recipient and tombstone blocks delayed duplicate',
      () async {
        await offer();
        final response = download();
        final request = await nonce();
        await h.jsonCall('DELETE', '$publisher/$id', token: token);
        expect((await response).statusCode, 404);
        expect((await upload(request, payload)).statusCode, 404);
        expect(await list(), isEmpty);
        await h.expectError(
          'PUT',
          '$publisher/$id',
          409,
          'conflict',
          token: token,
          data: info,
        );
      },
    );
    test(
      'revoked while reading bytes: both parties rechecked, metadata cascades',
      () async {
        await offer();
        final response = download();
        final request = await nonce();
        final chunks = StreamController<List<int>>();
        final put = upload(request, chunks.stream);
        await Future<void>.delayed(Duration.zero);
        await h.jsonCall(
          'DELETE',
          '$root/devices/$device/services/$grant',
          token: viewer,
        );
        chunks.add(payload);
        await chunks.close();
        expect((await put).statusCode, 403);
        expect((await response).statusCode, 403);
        expect(h.store.db.select('SELECT * FROM codeaw_artifacts'), isEmpty);
      },
    );
    test(
      'withdrawing a Run tombstones existing metadata even after re-sharing',
      () async {
        await offer();
        final saved = h.store.db.select(
          'SELECT runs FROM codeaw_devices WHERE id=?',
          [device],
        ).single['runs'];
        await h.jsonCall(
          'POST',
          '$root/self/withdraw',
          token: pc,
          data: {'v': 1, 'selection': 2, 'keep': []},
        );
        h.store.db.execute('UPDATE codeaw_devices SET runs=? WHERE id=?', [
          saved,
          device,
        ]);
        expect(await list(), isEmpty);
        expect((await download()).statusCode, 404);
        await h.expectError(
          'PUT',
          '$publisher/$id',
          409,
          'conflict',
          token: token,
          data: info,
        );
      },
    );
    test('Run withdrawal and expired metadata both remove access', () async {
      await offer();
      h.store.db.execute(
        "UPDATE codeaw_artifacts SET metadata=json_set(metadata,'\$.expiresAt',1)",
      );
      expect(await list(), isEmpty);
      expect((await download()).statusCode, 404);
      await h.jsonCall(
        'POST',
        '$root/self/withdraw',
        token: pc,
        data: {'v': 1, 'selection': 2, 'keep': []},
      );
      expect(
        (await h.call(
          'PUT',
          '$publisher/$id',
          token: token,
          data: info,
        )).statusCode,
        404,
      );
    });
  });
}
