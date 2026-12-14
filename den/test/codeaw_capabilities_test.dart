import 'dart:convert';
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';
import 'fake_mcp.dart';
import 'support.dart';

const root = 'v1/codeaw';
const key = '204b4595-67ef-4692-8a92-0cb3fe2abd23';
String sealed(int n) => base64.encode(List.filled(50, n));
typedef _Map = Map<String, Object?>;
void main() {
  late Harness h;
  late FakeMcpServer mcp;
  late String viewer, other, pair, base, pc, grant, endpoint, service;
  late _Map common;
  late int expires;
  setUp(() async {
    mcp = FakeMcpServer(requireToken: 'test-secret');
    h = Harness(
      config: const DenConfig(
        codeawReadOnly: true,
        codeawMobile: true,
        codeawConnectors: true,
        codeawGateway: true,
        upstreams: [
          Upstream(
            name: 'fixture',
            baseUrl: 'https://models.invalid/v1',
            apiKey: 'upstream-key',
            models: ['mock'],
          ),
        ],
      ),
      mcp: mcp.client(),
    );
    viewer = h.adminToken!;
    other = h.token(h.adminUser!);
    final c = await h.jsonCall(
      'POST',
      '$root/codes',
      token: viewer,
      data: {'v': 1, 'name': 'PC', 'shareRuns': false},
    );
    final d = await h.jsonCall(
      'POST',
      '$root/claim',
      data: {'v': 1, 'code': c['code']},
    );
    pair = d['token'] as String;
    base = '$root/devices/${d['deviceId']}';
    expires = DateTime.now().millisecondsSinceEpoch + 40000;
  });
  tearDown(() => h.close());
  Future<void> enable(String s) async {
    service = s;
    endpoint = '$root/self/$s';
    final scope = switch (s) {
      'connectors' => 'connectors:invoke',
      'gateway' => 'gateway:models',
      _ => 'mobile:request',
    };
    final c = await h.jsonCall(
      'POST',
      '$base/services',
      token: viewer,
      data: {'v': 1, 'scope': scope},
    );
    final claimed = await h.jsonCall(
      'POST',
      '$root/self/services/claim',
      token: pair,
      data: {'v': 1, 'scope': scope, 'code': c['code']},
    );
    pc = claimed['token'] as String;
    grant = claimed['grantId'] as String;
    common = {'v': 1, 'grantId': grant};
  }

  Future<_Map> send(_Map payload) => h.jsonCall(
    'POST',
    endpoint,
    token: pc,
    data: {...common, 'key': key, 'expiresAt': expires, 'payload': payload},
  );
  Future<_Map> read() => h.jsonCall('GET', '$endpoint/$key', token: pc);
  Future<_Map> item() async {
    final page = await h.jsonCall('GET', '$base/$service', token: viewer);
    return (page['requests'] as List).single as _Map;
  }

  _Map decision(_Map row, {bool allow = true}) => {
    ...common,
    'digest': row['digest'],
    'revision': 1,
    'expiresAt': expires,
    'allow': allow,
  };
  Future<_Map> approve(_Map data) => h.jsonCall(
    'POST',
    '$base/$service/$key/decide',
    token: viewer,
    data: data,
  );
  Future<_Map> connector() async {
    await enable('connectors');
    final c = await h.jsonCall(
      'POST',
      'v1/me/connectors',
      token: viewer,
      data: {
        'name': 'notes',
        'url': mcp.url.toString(),
        'displayName': 'Notes',
        'auth': 'bearer',
        'token': 'test-secret',
      },
    );
    final list = await h.jsonCall('GET', endpoint, token: pc);
    expect(jsonEncode(list), isNot(contains('test-secret')));
    final id = c['id'];
    final tools = await h.jsonCall('GET', '$endpoint/catalog/$id', token: pc);
    final echo = (tools['tools'] as List).whereType<_Map>().firstWhere(
      (t) => t['tool'] == 'echo',
    );
    return {
      'connectorId': id,
      'tool': 'echo',
      'signature': echo['signature'],
      'arguments': {'text': 'isolated note'},
    };
  }

  test(
    'gateway uses the existing metered provider, exact routes and separate authority',
    () async {
      await enable('gateway');
      final token = pc, id = grant;
      final models = await h.jsonCall('GET', 'v1/models', token: token);
      expect(((models['data'] as List).single as Map)['id'], 'fixture/mock');
      final data = {'model': 'fixture/mock', 'messages': []};
      await h.jsonCall('POST', 'v1/chat/completions', token: token, data: data);
      expect(h.requests.single.headers['authorization'], 'Bearer upstream-key');
      expect((jsonDecode(h.requests.single.body) as Map)['model'], 'mock');
      await h.expectError('GET', 'v1/me', 401, 'unauthorized', token: token);
      await h.expectError('GET', 'v1/models', 401, 'unauthorized', token: pair);
      await h.expectError(
        'GET',
        'v1/codeaw/self/connectors',
        403,
        'scope_denied',
        token: token,
      );
      await enable('connectors');
      await h.expectError('GET', 'v1/models', 403, 'scope_denied', token: pc);
      await h.jsonCall('DELETE', '$base/services/$id', token: viewer);
      await h.expectError(
        'POST',
        'v1/chat/completions',
        403,
        'scope_denied',
        token: token,
        data: data,
      );
      expect(h.requests, hasLength(1));
    },
  );
  int calls() => mcp.received.where((c) => c['method'] == 'tools/call').length;
  test(
    'connector uses scoped account secrets, exact viewer confirmation and only one MCP dispatch',
    () async {
      final args = await connector();
      await send(args);
      await send(args);
      final row = await item();
      expect((row['payload'] as Map)['arguments'], args['arguments']);
      expect(jsonEncode(row), isNot(contains('test-secret')));
      final d = decision(row);
      expect(calls(), 0);
      await h.expectError(
        'POST',
        '$base/connectors/$key/decide',
        403,
        'scope_denied',
        token: other,
        data: d,
      );
      await h.expectError(
        'POST',
        '$base/connectors/$key/decide',
        409,
        'stale_decision',
        token: viewer,
        data: {...d, 'digest': 'bad'},
      );
      expect(calls(), 0);
      expect((await approve(d))['state'], 'returned');
      expect(calls(), 1);
      expect(jsonEncode((await read())['result']), contains('isolated note'));
      await h.expectError(
        'POST',
        '$base/connectors/$key/decide',
        409,
        'stale_decision',
        token: viewer,
        data: d,
      );
      await send(args);
      expect(calls(), 1);
    },
  );
  test(
    'a connector returning a session renewal signal is not retried',
    () async {
      final args = await connector();
      mcp.callHandler = (_, _) => throw const FakeRpcError(-32022, 'refuse');
      await send(args);
      expect((await approve(decision(await item())))['state'], 'unknown');
      expect(calls(), 1);
    },
  );
  test(
    'cannot widen scope, retarget or use a disabled connector after review',
    () async {
      final args = await connector();
      await h.expectError('GET', endpoint, 401, 'unauthorized', token: pair);
      await h.expectError(
        'GET',
        '$root/self/mobile',
        403,
        'scope_denied',
        token: pc,
      );
      await h.expectError(
        'POST',
        endpoint,
        409,
        'connector_changed',
        token: pc,
        data: {
          ...common,
          'expiresAt': expires,
          'key': key,
          'payload': {...args, 'signature': 'altered'},
        },
      );
      await send(args);
      final d = decision(await item());
      await h.jsonCall(
        'PATCH',
        "v1/me/connectors/${args['connectorId']}",
        token: viewer,
        data: {
          'disabledTools': ['echo'],
        },
      );
      await h.expectError(
        'POST',
        '$base/connectors/$key/decide',
        409,
        'connector_changed',
        token: viewer,
        data: d,
      );
      expect(calls(), 0);
    },
  );
  test(
    'a declined phone action cannot later be presented as a completed lease',
    () async {
      await enable('mobile');
      await h.jsonCall(
        'PUT',
        '$base/mobile',
        token: viewer,
        data: {...common, 'expiresAt': expires, 'box': sealed(1)},
      );
      await send({'box': sealed(3)});
      final d = decision(await item(), allow: false);
      expect((await approve(d))['state'], 'declined');
      await h.expectError(
        'POST',
        '$base/mobile/$key/complete',
        409,
        'stale_decision',
        token: viewer,
        data: {
          ...common,
          'revision': 2,
          'expiresAt': expires,
          'digest': d['digest'],
          'box': sealed(4),
        },
      );
      expect((await read())['state'], 'declined');
    },
  );
  test(
    'phone presence must be fresh; a mobile lease is exact and never given twice',
    () async {
      await enable('mobile');
      await h.expectError(
        'POST',
        endpoint,
        409,
        'phone_offline',
        token: pc,
        data: {
          ...common,
          'expiresAt': expires,
          'key': key,
          'payload': {'box': sealed(3)},
        },
      );
      await h.jsonCall(
        'PUT',
        '$base/mobile',
        token: viewer,
        data: {...common, 'expiresAt': expires, 'box': sealed(1)},
      );
      expect((await h.jsonCall('GET', endpoint, token: pc))['box'], sealed(1));
      await send({'box': sealed(3)});
      final d = decision(await item());
      expect((await approve(d))['state'], 'dispatching');
      await h.expectError(
        'POST',
        '$base/mobile/$key/decide',
        409,
        'stale_decision',
        token: viewer,
        data: d,
      );
      await h.jsonCall(
        'POST',
        '$base/mobile/$key/complete',
        token: viewer,
        data: {
          ...common,
          'revision': 2,
          'expiresAt': expires,
          'digest': d['digest'],
          'box': sealed(4),
        },
      );
      expect((await read())['result'], {'box': sealed(4)});
      await h.jsonCall('DELETE', '$base/services/$grant', token: viewer);
      await h.expectError(
        'GET',
        '$endpoint/$key',
        403,
        'scope_denied',
        token: pc,
      );
      expect(h.store.db.select('SELECT * FROM codeaw_requests'), isEmpty);
      expect(
        h.store.db.select('SELECT * FROM codeaw_mobile_presence'),
        isEmpty,
      );
    },
  );
}
