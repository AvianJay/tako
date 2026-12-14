import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

import 'support.dart';

const pcPath = 'v1/codeaw/self/memory';
const id = 'deab1472-4dc5-4345-afbf-970d7a510f23';
const other = '0ae0a6cc-ee03-4aee-bfe4-45be6c8ede80';
const op = '14125782-8b6f-4be3-a58f-55376ca13677';
const op2 = '31f33d49-adc1-4ec5-a6c7-90234d669783';
const op3 = '51f33d49-adc1-4ec5-a6c7-90234d669783';

void main() {
  test('v1 alone does not enable shared collections', () async {
    final h = Harness(config: const DenConfig(codeawReadOnly: true));
    addTearDown(h.close);
    expect((await h.call('GET', pcPath, asAdmin: true)).statusCode, 404);
    expect(
      (await h.jsonCall('GET', 'v1/info'))['features'],
      isNot(contains('codeaw-memory-v1')),
    );
  });
  group('selected grant-bound memory', () {
    late Harness h;
    late String viewer, sibling, paired, device, token, grant, viewerPath;
    late Map<String, Object?> create, accept, edit, remove;
    Future<Map<String, Object?>> issue(String scope) async {
      final code = await h.jsonCall(
        'POST',
        'v1/codeaw/devices/$device/services',
        token: viewer,
        data: {'v': 1, 'scope': scope},
      );
      return h.jsonCall(
        'POST',
        'v1/codeaw/self/services/claim',
        token: paired,
        data: {'v': 1, 'scope': scope, 'code': code['code']},
      );
    }

    setUp(() async {
      h = Harness(
        config: const DenConfig(
          codeawReadOnly: true,
          codeawMemory: true,
          codeawCommands: true,
        ),
      );
      viewer = h.adminToken!;
      sibling = h.token(h.adminUser!);
      final code = await h.jsonCall(
        'POST',
        'v1/codeaw/codes',
        token: viewer,
        data: {'v': 1, 'name': 'fixture', 'shareRuns': false},
      );
      final pairing = await h.jsonCall(
        'POST',
        'v1/codeaw/claim',
        data: {'v': 1, 'code': code['code']},
      );
      device = pairing['deviceId'] as String;
      paired = pairing['token'] as String;
      viewerPath = 'v1/codeaw/devices/$device/memory';
      final auth = await issue('memory:sync');
      token = auth['token'] as String;
      grant = auth['grantId'] as String;
      final common = {'v': 1, 'id': id, 'grantId': grant};
      create = {
        ...common,
        'action': 'put',
        'kind': 'preference',
        'expected': 0,
        'operation': op,
        'value': 'short replies fixture',
      };
      accept = {...common, 'action': 'accept', 'expected': 1};
      edit = {
        ...create,
        'value': 'edited fixture',
        'expected': 1,
        'operation': op2,
      };
      remove = {...common, 'action': 'delete', 'expected': 2, 'operation': op3};
    });
    tearDown(() => h.close());
    Future<Map<String, Object?>> write(
      Map<String, Object?> data, {
      bool pc = true,
    }) => h.jsonCall(
      'POST',
      pc ? pcPath : viewerPath,
      token: pc ? token : viewer,
      data: data,
    );
    Future<List<Map<String, Object?>>> read({bool pc = false}) async =>
        ((await h.jsonCall(
                  'GET',
                  pc ? pcPath : viewerPath,
                  token: pc ? token : viewer,
                ))['records']
                as List)
            .cast<Map<String, Object?>>();
    Future<int> post(Map<String, Object?> data, {bool pc = true}) async =>
        (await h.call(
          'POST',
          pc ? pcPath : viewerPath,
          token: pc ? token : viewer,
          data: data,
        )).statusCode;
    Future<void> revoke() async {
      await h.jsonCall(
        'DELETE',
        'v1/codeaw/devices/$device/services/$grant',
        token: viewer,
      );
    }

    test('exact viewer only, separate scope and non-account storage', () async {
      final command = await issue('commands:execute');
      expect((await h.call('GET', pcPath, token: paired)).statusCode, 401);
      expect(
        (await h.call(
          'GET',
          pcPath,
          token: command['token'] as String,
        )).statusCode,
        403,
      );
      expect((await h.call('GET', viewerPath, token: sibling)).statusCode, 403);
      expect(
        (await h.call(
          'POST',
          viewerPath,
          token: sibling,
          data: create,
        )).statusCode,
        403,
      );
      expect(await read(), isEmpty);
      await write(create);
      expect(h.store.db.select('SELECT * FROM records'), isEmpty);
      expect(
        h.store.db.select('SELECT * FROM codeaw_memory').single['value'],
        isNot(create['value']),
      );
      expect((await read()).single['value'], create['value']);
      expect(
        (await h.call(
          'GET',
          '$viewerPath/$id/history',
          token: sibling,
        )).statusCode,
        403,
      );
    });
    test(
      'exact edits, review by peer, provenance, no stale approvals or undelete',
      () async {
        expect((await write(create))['revision'], 1);
        expect((await write(create))['revision'], 1);
        expect(await post({...create, 'value': 'changed'}), 409);
        expect(await post(accept), 409);
        expect((await read()).single['linked'], isFalse);
        expect(await post(edit, pc: false), 409);
        await write(accept, pc: false);
        expect((await read(pc: true)).single['linked'], isTrue);
        await write(edit, pc: false);
        final row = (await read(pc: true)).single;
        expect(row['revision'], 2);
        expect(row['origin'], 'codeaw');
        expect(row['author'], 'tako');
        expect(row['linked'], isFalse);
        expect(await post(accept), 409);
        expect(await post(create), 409);
        await write(remove);
        await write(remove);
        expect((await read()).single['value'], isNull);
        expect((await read()).single['revision'], 3);
        expect(await post({...edit, 'expected': 3}), 409);
        expect(await post(edit, pc: false), 409);
        final audit = await h.jsonCall(
          'GET',
          '$viewerPath/$id/history',
          token: viewer,
        );
        expect(
          (audit['history'] as List).cast<Map<String, Object?>>().map(
            (e) => e['author'],
          ),
          ['codeaw', 'tako', 'codeaw'],
        );
        expect(jsonEncode(audit), isNot(contains('fixture')));
        expect(
          h.store.db.select('SELECT * FROM codeaw_memory').single['value'],
          isNull,
        );
      },
    );
    test(
      'one winner for two simultaneous edits and one live alias per grant',
      () async {
        await write({
          ...create,
          'kind': 'identity',
          'value': 'Fixture',
        }, pc: false);
        expect(
          await post({
            ...create,
            'id': other,
            'operation': op3,
            'kind': 'identity',
          }),
          409,
        );
        await write(accept);
        final statuses = await Future.wait([
          post({...edit, 'kind': 'identity', 'value': 'Version 2'}),
          post({
            ...edit,
            'kind': 'identity',
            'value': 'Version 2b',
            'operation': op3,
          }, pc: false),
        ]);
        expect(statuses, unorderedEquals([200, 409]));
        expect((await read()).single['revision'], 2);
      },
    );
    test(
      'no session, path, system instruction, private file or policy fields',
      () async {
        for (final patch in [
          {'v': 1.0},
          {'expected': -1},
          {'value': 'a\nb'},
          {'value': '\u202eabc'},
          {'value': 'x' * 481},
          {'kind': 'identity', 'value': 'x' * 41},
          {'kind': 'local_private'},
          {'kind': 'session'},
          {'kind': 'persona'},
          {'source': 'local.md'},
          {'sessionId': 'any'},
          {'system': 'test'},
          {'linked': true},
          {'author': 'codeaw'},
          {'id': '../../private'},
          {'operation': null},
        ]) {
          expect(await post({...create, ...patch}), 400);
        }
        expect(await post({...create, 'grantId': 'different'}), 403);
        expect(await read(), isEmpty);
      },
    );
    test(
      'grant replacement cascades history and cannot replay an old edit',
      () async {
        await write(create);
        await revoke();
        expect(
          h.store.db.select('SELECT * FROM codeaw_memory_versions'),
          isEmpty,
        );
        expect(h.store.db.select('SELECT * FROM codeaw_memory'), isEmpty);
        expect((await h.call('GET', pcPath, token: token)).statusCode, 403);
        await issue('memory:sync');
        expect(await post(edit, pc: false), 403);
        expect(await read(), isEmpty);
      },
    );
    test('in-flight write fails closed on revocation', () async {
      final stream = StreamController<List<int>>();
      final result = h.server.handler(
        Request(
          'POST',
          Uri.parse('https://den.test/$pcPath'),
          headers: {
            'authorization': 'Bearer $token',
            'content-type': 'application/json',
          },
          body: stream.stream,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await revoke();
      stream.add(utf8.encode(jsonEncode(create)));
      await stream.close();
      expect((await result).statusCode, 403);
      expect(h.store.db.select('SELECT * FROM codeaw_memory'), isEmpty);
    });
    test('expired grant rejects lookup, writes and history', () async {
      await write(create);
      h.store.db.execute('UPDATE codeaw_services SET expires_at=1 WHERE id=?', [
        grant,
      ]);
      expect((await h.call('GET', pcPath, token: token)).statusCode, 403);
      expect(
        (await h.call(
          'GET',
          '$viewerPath/$id/history',
          token: viewer,
        )).statusCode,
        403,
      );
      expect(await post(edit), 403);
    });
  });
}
