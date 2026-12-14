import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

import 'support.dart';

typedef _Json = Map<String, Object?>;

const _self = 'v1/codeaw/self/delegations';
String _alias(int n) =>
    'daf11455-0eaf-406d-af20-${n.toString().padLeft(12, '0')}';
String _box(int n) => base64.encode(List.filled(60, n));
int _now() => DateTime.now().millisecondsSinceEpoch;

void main() {
  test('commands and read-only never advertise or enable delegation', () async {
    final h = Harness(
      config: const DenConfig(codeawReadOnly: true, codeawCommands: true),
    );
    addTearDown(h.close);
    expect(
      (await h.jsonCall('GET', 'v1/info'))['features'],
      isNot(contains('codeaw-delegation-v1')),
    );
    expect((await h.call('GET', _self, asAdmin: true)).statusCode, 404);
  });
  group('explicit agent service', () {
    late Harness h;
    late String viewer, sibling, device, pair, pc, grant, phone;
    Future<_Json> issue(String scope) async {
      final code = await h.jsonCall(
        'POST',
        'v1/codeaw/devices/$device/services',
        token: viewer,
        data: {'v': 1, 'scope': scope},
      );
      return h.jsonCall(
        'POST',
        'v1/codeaw/self/services/claim',
        token: pair,
        data: {'v': 1, 'scope': scope, 'code': code['code']},
      );
    }

    setUp(() async {
      h = Harness(
        config: const DenConfig(
          codeawReadOnly: true,
          codeawCommands: true,
          codeawDelegation: true,
          codeawMobile: true,
          codeawGateway: true,
        ),
      );
      viewer = h.adminToken!;
      sibling = h.token(h.adminUser!);
      final code = await h.jsonCall(
        'POST',
        'v1/codeaw/codes',
        token: viewer,
        data: {'v': 1, 'name': 'test', 'shareRuns': false},
      );
      final value = await h.jsonCall(
        'POST',
        'v1/codeaw/claim',
        data: {'v': 1, 'code': code['code']},
      );
      pair = value['token'] as String;
      device = value['deviceId'] as String;
      phone = 'v1/codeaw/devices/$device/delegations';
      final auth = await issue('agents:delegate');
      grant = auth['grantId'] as String;
      pc = auth['token'] as String;
    });
    tearDown(() => h.close());
    _Json common() => {'v': 1, 'grantId': grant};
    _Json submit([int n = 1, bool inbound = false]) => {
      ...common(),
      'key': _alias(n * 3),
      'parent': _alias(n * 3 + 1),
      'root': _alias(n * 3 + 1),
      'child': _alias(n * 3 + 2),
      'direction': inbound ? 'toTako' : 'toCodeaw',
      'depth': 1,
      'budget': 1,
      'expiresAt': _now() + 90000,
      'box': _box(n),
    };
    Future<_Json> post(
      _Json data, {
      bool fromPc = false,
      String path = '',
      int status = 200,
    }) async {
      final result = await h.jsonCall(
        'POST',
        '${fromPc ? _self : phone}$path',
        token: fromPc ? pc : viewer,
        data: data,
        status: status,
      );
      if (status != 200) return result;
      expect(result['grantId'], grant);
      return result['item'] as _Json;
    }

    Future<List<_Json>> list() async =>
        ((await h.jsonCall('GET', phone, token: viewer))['items'] as List)
            .cast<_Json>();
    test(
      'wrong device, publisher, gateway, mobile, command grants and spoofed sender refused',
      () async {
        expect((await h.call('GET', _self, token: pair)).statusCode, 401);
        expect((await h.call('GET', phone, token: sibling)).statusCode, 403);
        for (final scope in [
          'commands:execute',
          'mobile:request',
          'gateway:models',
        ]) {
          final auth = await issue(scope);
          expect(
            (await h.call(
              'GET',
              _self,
              token: auth['token'] as String,
            )).statusCode,
            403,
          );
        }
        expect(
          (await h.call(
            'GET',
            'v1/codeaw/self/commands',
            token: pc,
          )).statusCode,
          403,
        );
        await post(submit(), fromPc: true, status: 403);
        await post(submit(1, true), status: 403);
        await post({...submit(), 'grantId': device}, status: 403);
        expect(await list(), isEmpty);
      },
    );
    test(
      'one sender, one receiver, one irrevocable claim even after lost ACK',
      () async {
        final data = submit();
        final pending = await post(data);
        expect(pending['state'], 'pending');
        expect(await post(data), pending);
        await post({...data, 'box': _box(77)}, status: 409);
        await post(submit(2), status: 409);
        final key = data['key'];
        final claim = {...common(), 'revision': 1};
        await post(claim, path: '/$key/claim', status: 403);
        final running = await post(claim, path: '/$key/claim', fromPc: true);
        expect(running['state'], 'running');
        await post(claim, path: '/$key/claim', fromPc: true, status: 409);
        expect(await post(data), running);
        final done = {
          ...common(),
          'revision': 2,
          'state': 'completed',
          'result': _box(98),
        };
        await post(done, path: '/$key/finish', status: 403);
        final completed = await post(done, path: '/$key/finish', fromPc: true);
        expect(completed['revision'], 3);
        expect(await post(done, path: '/$key/finish', fromPc: true), completed);
        await post(
          {...done, 'result': _box(99)},
          path: '/$key/finish',
          fromPc: true,
          status: 409,
        );
        expect((await list()).single, completed);
        await post(
          {...submit(2, true), 'parent': data['child'], 'root': data['child']},
          fromPc: true,
          status: 409,
        );
        await post({
          ...submit(2),
          'parent': data['parent'],
          'root': data['parent'],
        }, status: 409);
      },
    );
    test(
      'cancel pending vs requested vs confirmed and receiver decline',
      () async {
        final a = submit(1, true), b = submit(2, true), c = submit(3, true);
        final one = {...common(), 'revision': 1};
        await post(a, fromPc: true);
        expect(
          (await post(one, path: '/${a["key"]}/cancel', fromPc: true))['state'],
          'cancelled',
        );
        await post(one, path: '/${a["key"]}/claim', status: 409);
        await post(b, fromPc: true);
        final key = b['key'];
        await post(one, path: '/$key/claim');
        await post({...one, 'revision': 2}, path: '/$key/cancel', status: 403);
        expect(
          (await post(
            {...one, 'revision': 2},
            path: '/$key/cancel',
            fromPc: true,
          ))['state'],
          'cancelling',
        );
        await post(
          {...one, 'revision': 2, 'state': 'completed', 'result': _box(8)},
          path: '/$key/finish',
          status: 409,
        );
        expect(
          (await post({
            ...one,
            'revision': 3,
            'state': 'cancelled',
            'result': _box(9),
          }, path: '/$key/finish'))['state'],
          'cancelled',
        );
        await post(c, fromPc: true);
        expect(
          (await post({
            ...one,
            'state': 'declined',
            'result': _box(1),
          }, path: '/${c["key"]}/finish'))['state'],
          'declined',
        );
      },
    );
    test(
      'fail closed on altered root/depth/budget, deadline, duplicate aliases and arbitrary fields',
      () async {
        final data = submit();
        for (final extra in <_Json>[
          {'depth': 2},
          {'depth': 1.0},
          {'budget': 2},
          {'root': _alias(12)},
          {'child': data['key']},
          {'executor': 'shell'},
          {'expiresAt': _now() - 1},
          {'expiresAt': _now() + 130000},
          {'box': 'unsealed'},
        ]) {
          await post({...data, ...extra}, status: 400);
        }
        expect(await list(), isEmpty);
      },
    );
    test(
      'expiry before claim vs outcome unknown after admission; 8 per grant',
      () async {
        for (var n = 1; n <= 8; n++) {
          final data = submit(n);
          await post(data);
          if (n == 2) {
            await post(
              {...common(), 'revision': 1},
              path: '/${data["key"]}/claim',
              fromPc: true,
            );
          }
          h.store.db.execute(
            'UPDATE codeaw_delegations SET expires_at=1 WHERE grant_id=?',
            [grant],
          );
          final row = (await list()).first;
          expect(row['state'], n == 2 ? 'unknown' : 'expired');
          expect(row['result'], isNull);
        }
        await post(submit(10), status: 429);
      },
    );
    test(
      'revoke during body read and grant replacement never carry an old action',
      () async {
        final stream = StreamController<List<int>>();
        final data = submit();
        final running = h.server.handler(
          Request(
            'POST',
            Uri.parse('https://den.test/$phone'),
            headers: {'authorization': 'Bearer $viewer'},
            body: stream.stream,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await h.jsonCall(
          'DELETE',
          'v1/codeaw/devices/$device/services/$grant',
          token: viewer,
        );
        final fresh = await issue('agents:delegate');
        stream.add(utf8.encode(jsonEncode(data)));
        await stream.close();
        expect((await running).statusCode, 403);
        expect((await h.call('GET', _self, token: pc)).statusCode, 403);
        expect(fresh['grantId'], isNot(grant));
        expect(await list(), isEmpty);
      },
    );
    test('viewer revocation immediately blocks both parties', () async {
      await post(submit());
      h.store.db.execute('UPDATE devices SET revoked=1');
      expect((await h.call('GET', _self, token: pc)).statusCode, 403);
      expect((await h.call('GET', phone, token: viewer)).statusCode, 401);
    });
  });
}
