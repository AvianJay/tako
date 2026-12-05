import 'dart:convert';

import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

import 'fake_mcp.dart';
import 'run_support.dart';
import 'support.dart';

void main() {
  late Harness h;
  late FakeMcpServer mcp;
  late ScriptedUpstream upstream;
  late User ana;
  late String token;

  Future<void> start({FakeMcpServer? server}) async {
    mcp = server ?? FakeMcpServer(requireToken: 'secret-token');
    upstream = ScriptedUpstream();
    h = Harness(upstream: upstream.client, mcp: mcp.client());
    await h.provider();
    ana = h.addUser('ana');
    token = h.token(ana);
  }

  tearDown(() => h.close());

  Future<Map<String, Object?>> addOwn(Map<String, Object?> data) => h.jsonCall(
    'POST',
    'v1/me/connectors',
    token: token,
    data: {'name': 'notes', 'url': mcp.url.toString(), ...data},
  );

  test('users keep their own connectors; secrets never come back', () async {
    await start();
    final created = await addOwn({
      'displayName': 'Notes',
      'auth': 'bearer',
      'token': 'secret-token',
    });
    expect(created['name'], 'notes');
    expect(created['source'], 'user');
    expect(created['hasToken'], isTrue);
    expect(created['ready'], isTrue);
    expect(created, isNot(contains('token')));
    final id = created['id'] as String;

    final listed = await h.jsonCall('GET', 'v1/me/connectors', token: token);
    expect(jsonEncode(listed), isNot(contains('secret-token')));
    final row = h.store.db.select('SELECT secret FROM connectors');
    expect(row.single['secret'] as String, isNot(contains('secret-token')));

    await h.expectError(
      'POST',
      'v1/me/connectors',
      409,
      'name_taken',
      token: token,
      data: {'name': 'notes', 'url': mcp.url.toString()},
    );
    await h.expectError(
      'POST',
      'v1/me/connectors',
      400,
      'invalid_name',
      token: token,
      data: {'name': 'Bad Name', 'url': mcp.url.toString()},
    );
    await h.expectError(
      'POST',
      'v1/me/connectors',
      400,
      'invalid_header',
      token: token,
      data: {
        'name': 'other',
        'url': mcp.url.toString(),
        'auth': 'headers',
        'headers': {'Mcp-Protocol-Version': 'x'},
      },
    );
    // Users cannot point their connectors at the server's own network.
    await h.expectError(
      'POST',
      'v1/me/connectors',
      400,
      'private_address',
      token: token,
      data: {'name': 'local', 'url': 'http://127.0.0.1:9/mcp'},
    );

    // Changing other fields keeps the token.
    final renamed = await h.jsonCall(
      'PATCH',
      'v1/me/connectors/$id',
      token: token,
      data: {'displayName': 'My notes'},
    );
    expect(renamed['displayName'], 'My notes');
    expect(renamed['hasToken'], isTrue);
    final tested = await h.jsonCall(
      'POST',
      'v1/me/connectors/$id/test',
      token: token,
    );
    expect(tested, containsPair('ok', true));
    expect(tested['tools'], 3);

    // Another account sees none of it.
    final bob = h.token(h.addUser('bob'));
    final theirs = await h.jsonCall('GET', 'v1/connectors', token: bob);
    expect(theirs['connectors'], isEmpty);
    await h.expectError(
      'GET',
      'v1/connectors/$id/tools',
      404,
      'not_found',
      token: bob,
    );

    await h.jsonCall('DELETE', 'v1/me/connectors/$id', token: token);
    final after = await h.jsonCall('GET', 'v1/connectors', token: token);
    expect(after['connectors'], isEmpty);

    await h.jsonCall(
      'PATCH',
      'v1/admin/users/${ana.id}',
      asAdmin: true,
      data: {
        'permissions': {'ownConnectors': false},
      },
    );
    await h.expectError(
      'GET',
      'v1/me/connectors',
      403,
      'forbidden',
      token: token,
    );
  });

  test('tools are listed and called over MCP with the stored token', () async {
    await start();
    final id =
        (await addOwn({'auth': 'bearer', 'token': 'secret-token'}))['id']
            as String;
    final tools = await h.jsonCall(
      'GET',
      'v1/connectors/$id/tools',
      token: token,
    );
    final list = (tools['tools'] as List).cast<Map<String, Object?>>();
    expect([for (final t in list) t['name']], ['echo', 'add', 'boom']);
    expect(list.first['modelName'], 'notes__echo');
    expect(list.first['readOnly'], isTrue);
    expect(list.first['enabled'], isTrue);

    final echoed = await h.jsonCall(
      'POST',
      'v1/connectors/$id/call',
      token: token,
      data: {
        'name': 'echo',
        'arguments': {'text': 'hello there'},
      },
    );
    expect(echoed['isError'], isFalse);
    expect((echoed['content'] as List).single, {
      'type': 'text',
      'text': 'hello there',
    });
    final failed = await h.jsonCall(
      'POST',
      'v1/connectors/$id/call',
      token: token,
      data: {'name': 'boom'},
    );
    expect(failed['isError'], isTrue);
    expect(
      mcp.calls
          .where((c) => c.url.host == 'mcp.test')
          .every((c) => c.headers['authorization'] == 'Bearer secret-token'),
      isTrue,
    );

    // Turning a tool off hides it from calls.
    await h.jsonCall(
      'PATCH',
      'v1/me/connectors/$id',
      token: token,
      data: {
        'disabledTools': ['boom'],
      },
    );
    await h.expectError(
      'POST',
      'v1/connectors/$id/call',
      404,
      'not_found',
      token: token,
      data: {'name': 'boom'},
    );

    final listed = await h.jsonCall('GET', 'v1/connectors', token: token);
    final status = ((listed['connectors'] as List).single as Map)['status'];
    expect(status, containsPair('toolCount', 3));
    expect(status, containsPair('ok', true));

    // A wrong token is a failed connector, not a server error.
    await h.jsonCall(
      'PATCH',
      'v1/me/connectors/$id',
      token: token,
      data: {'token': 'wrong'},
    );
    final refused = await h.jsonCall(
      'POST',
      'v1/me/connectors/$id/test',
      token: token,
    );
    expect(refused['ok'], isFalse);
  });

  test('cloud runs offer connector tools to the model and call them', () async {
    await start();
    await addOwn({'auth': 'bearer', 'token': 'secret-token'});
    final pushed = await h.jsonCall(
      'POST',
      'v1/sync/push',
      token: token,
      data: {'changes': conversationChanges()},
    );
    expect([
      for (final r in pushed['results'] as List) (r as Map)['status'],
    ], everyElement('ok'));
    upstream.replies
      ..add(toolReply('notes__echo', {'text': 'ping'}))
      ..add(textReply('The connector said ping.'));
    final created = await h.jsonCall(
      'POST',
      'v1/runs',
      token: token,
      status: 202,
      data: {'conversationId': 'c1'},
    );
    Map<String, Object?> run = created;
    for (
      var i = 0;
      i < 400 && {'queued', 'running'}.contains(run['status']);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      run = await h.jsonCall('GET', 'v1/runs/${created['id']}', token: token);
    }
    expect(run['status'], 'done', reason: jsonEncode(run));
    expect(run['connectors'], hasLength(1));
    expect(run['tools'], containsAll(['notes__echo', 'web_fetch']));

    final first = upstream.requests.first;
    final offered = {
      for (final t in first['tools'] as List)
        ((t as Map)['function'] as Map)['name']: t['function'],
    };
    expect(offered.keys, containsAll(['notes__echo', 'notes__add']));
    expect(
      (offered['notes__echo'] as Map)['description'],
      contains('(notes connector)'),
    );
    final system =
        ((first['messages'] as List).first as Map)['content'] as String;
    expect(system, contains('Use echo to repeat text.'));

    final ids = (run['messageIds'] as List).cast<String>();
    final result = h.store.record(ana, 'messages', ids[1])!.data as Map;
    final block = (result['content'] as List).single as Map;
    expect(block['toolName'], 'notes__echo');
    expect(block['content'], 'ping');
    expect(
      mcp.received.where((m) => m['method'] == 'tools/call').single['params'],
      containsPair('name', 'echo'),
    );
  });

  test('shared connectors follow the access list', () async {
    await start(server: FakeMcpServer());
    final bob = h.addUser('bob');
    final shared = await h.jsonCall(
      'POST',
      'v1/admin/connectors',
      asAdmin: true,
      data: {
        'name': 'team',
        'url': mcp.url.toString(),
        'access': {
          'allUsers': false,
          'userIds': [ana.id],
        },
      },
    );
    expect(shared['source'], 'admin');
    expect(shared['access'], {
      'allUsers': false,
      'userIds': [ana.id],
    });
    final mine = await h.jsonCall('GET', 'v1/connectors', token: token);
    final item = (mine['connectors'] as List).single as Map;
    expect(item['name'], 'team');
    expect(item, isNot(contains('access')));
    final theirs = await h.jsonCall(
      'GET',
      'v1/connectors',
      token: h.token(bob),
    );
    expect(theirs['connectors'], isEmpty);
    // Users cannot change shared connectors through their own routes.
    await h.expectError(
      'PATCH',
      'v1/me/connectors/${shared['id']}',
      404,
      'not_found',
      token: token,
      data: {'displayName': 'Mine'},
    );
    await h.expectError(
      'GET',
      'v1/admin/connectors',
      403,
      'forbidden',
      token: token,
    );
  });

  test('OAuth connectors connect through the browser flow', () async {
    await start(server: FakeMcpServer(requireToken: 'oauth-access'));
    final created = await addOwn({'name': 'cal', 'auth': 'oauth'});
    final id = created['id'] as String;
    expect(created['oauth'], containsPair('connected', false));
    expect(created['ready'], isFalse);
    await h.expectError(
      'GET',
      'v1/connectors/$id/tools',
      409,
      'oauth_required',
      token: token,
    );

    Future<Uri> authorize() async {
      final started = await h.jsonCall(
        'POST',
        'v1/connectors/$id/oauth/start',
        token: token,
        data: {'return': '/settings'},
      );
      expect(h.cookie, startsWith('tako_connector='));
      return mcp.authorize(Uri.parse(started['url'] as String));
    }

    Future<Uri> callback(Uri redirect) async {
      expect(redirect.path, '/v1/connectors/oauth/callback');
      final response = await h.call(
        'GET',
        'v1/connectors/oauth/callback?${redirect.query}',
      );
      expect(response.statusCode, 302);
      return Uri.parse(response.headers['location']!);
    }

    // A response claiming another issuer is refused (RFC 9207).
    final forged = await authorize();
    final refused = await callback(
      forged.replace(
        queryParameters: {
          ...forged.queryParameters,
          'iss': 'https://evil.test',
        },
      ),
    );
    expect(refused.queryParameters['connectorError'], 'oauth_failed');

    final redirect = await authorize();
    final back = await callback(redirect);
    expect(back.path, '/settings');
    expect(back.queryParameters, {'connector': id, 'connected': '1'});
    // The state is used once.
    final replayed = await callback(redirect);
    expect(replayed.queryParameters['connectorError'], 'invalid_state');
    expect(mcp.registrations, hasLength(1));

    final listed = await h.jsonCall('GET', 'v1/connectors', token: token);
    final item = (listed['connectors'] as List).single as Map;
    expect(item['oauth'], containsPair('connected', true));
    expect(item['ready'], isTrue);
    expect(jsonEncode(listed), isNot(contains('oauth-access')));
    final tools = await h.jsonCall(
      'GET',
      'v1/connectors/$id/tools',
      token: token,
    );
    expect(tools['tools'], hasLength(3));
    expect(mcp.calls.last.headers['authorization'], 'Bearer oauth-access');

    await h.jsonCall('DELETE', 'v1/connectors/$id/oauth', token: token);
    final after = await h.jsonCall('GET', 'v1/connectors', token: token);
    expect(
      ((after['connectors'] as List).single as Map)['oauth'],
      containsPair('connected', false),
    );
  });
}
