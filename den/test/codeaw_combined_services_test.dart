import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('six Connected services coexist and revoke independently', () async {
    final h = Harness(
      config: const DenConfig(
        codeawReadOnly: true,
        codeawCommands: true,
        codeawArtifacts: true,
        codeawMemory: true,
        codeawConnectors: true,
        codeawGateway: true,
        codeawMobile: true,
      ),
    );
    addTearDown(h.close);
    final viewer = h.adminToken!;
    const root = 'v1/codeaw';
    const scopes = {
      'commands:execute',
      'artifacts:share',
      'memory:sync',
      'connectors:invoke',
      'gateway:models',
      'mobile:request',
    };
    final code = await h.jsonCall(
      'POST',
      '$root/codes',
      token: viewer,
      data: {'v': 1, 'name': 'all-scopes fixture', 'shareRuns': true},
    );
    final pair = await h.jsonCall(
      'POST',
      '$root/claim',
      data: {'v': 1, 'code': code['code']},
    );
    final base = '$root/devices/${pair['deviceId']}';
    final listing = '$base/services';
    Future<Map<String, Object?>> list() =>
        h.jsonCall('GET', listing, token: viewer);
    expect((await list())['available'], unorderedEquals(scopes));
    expect((await list())['services'], isEmpty);
    expect(
      (await h.jsonCall('GET', 'v1/info'))['features'],
      containsAll({
        'codeaw-commands-v1',
        'codeaw-artifacts-v1',
        'codeaw-memory-v1',
        'codeaw-connectors-v1',
        'codeaw-gateway-v1',
        'codeaw-mobile-v1',
      }),
    );
    final issued = <String, Map<String, Object?>>{};
    for (final scope in scopes) {
      final proof = await h.jsonCall(
        'POST',
        listing,
        token: viewer,
        data: {'v': 1, 'scope': scope},
      );
      issued[scope] = await h.jsonCall(
        'POST',
        '$root/self/services/claim',
        token: pair['token'] as String,
        data: {'v': 1, 'scope': scope, 'code': proof['code']},
      );
    }
    expect(issued.values.map((v) => v['grantId']).toSet(), hasLength(6));
    expect(issued.values.map((v) => v['token']).toSet(), hasLength(6));
    final active = (await list())['services'] as List;
    expect(active.map((v) => (v as Map)['scope']), unorderedEquals(scopes));
    final revoke = issued['memory:sync']!['grantId'];
    await h.jsonCall('DELETE', '$listing/$revoke', token: viewer);
    final remaining = (await list())['services'] as List;
    expect(
      remaining.map((v) => (v as Map)['scope']),
      unorderedEquals(scopes.difference({'memory:sync'})),
    );
    final denied = await h.call(
      'GET',
      '$root/self/memory',
      token: issued['mobile:request']!['token'] as String,
    );
    expect(denied.statusCode, 403);
    await h.jsonCall('DELETE', base, token: viewer);
    expect(h.store.db.select('SELECT * FROM codeaw_services'), isEmpty);
  });
}
