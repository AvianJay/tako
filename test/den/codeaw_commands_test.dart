import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/codeaw_commands.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/ui/den/codeaw_services_panel.dart';

const _device = 'd12345678901234567890';
const _grant = 's12345678901234567890';
const _id = '8c216c4a-3d27-4af1-b1c7-aa10c7116bea';
const _request = '34792a78-ca0c-4053-99c2-59a4d1a5af24';
final _secret = List<int>.filled(32, 42);
final _key = base64Url.encode(_secret).replaceAll('=', '');
final _uri = Uri.parse('https://den.invalid');
typedef _Map = Map<String, Object?>;
Future<String> _seal(List<Object> fields, _Map data) async {
  final box = await AesGcm.with256bits().encrypt(
    utf8.encode(jsonEncode(data)),
    secretKey: SecretKey(_secret),
    aad: utf8.encode(jsonEncode(['connected:v1', _device, _grant, ...fields])),
  );
  return base64.encode(box.concatenation());
}

http.Response _response(_Map body) => http.Response(jsonEncode(body), 200);
void main() {
  test(
    'wrong key, wrong PC, insecure server or altered revision never unlock a result',
    () async {
      final proof = await _seal(['capabilities'], {'personal': true});
      final result = await _seal(
        ['result', _request, _id, 2, 'completed'],
        {'text': 'hello'},
      );
      var revision = 2;
      final api = DenClient(
        _uri,
        client: MockClient(
          (request) async => _response({
            'v': 1,
            'grantId': _grant,
            'proof': proof,
            'commands': [
              {
                'key': _request,
                'runId': _id,
                'kind': 'create',
                'delivery': 'accepted',
                'result': {
                  'box': result,
                  'state': 'completed',
                  'revision': revision,
                },
              },
            ],
          }),
        ),
      );
      addTearDown(api.close);
      final tasks = CodeawTasks(api, _device, _grant, _key);
      expect((await tasks.list()).items.single['view'], {'text': 'hello'});
      await expectLater(
        CodeawTasks(
          api,
          _device,
          _grant,
          base64Url.encode(List.filled(32, 9)).replaceAll('=', ''),
        ).list(),
        throwsA(anything),
      );
      await expectLater(
        CodeawTasks(api, _grant, _grant, _key).list(),
        throwsA(anything),
      );
      revision++;
      await expectLater(tasks.list(), throwsA(anything));
      expect(
        () => CodeawTasks(
          DenClient(Uri.parse('http://den.invalid')),
          _device,
          _grant,
          _key,
        ),
        throwsFormatException,
      );
    },
  );

  testWidgets(
    'authorized device → unlock → choose executor → submit encrypted command → review exact operation',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(365, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final expires = DateTime.now().millisecondsSinceEpoch + 100000;
      final device = CodeawDevice.fromJson({
        'type': 'codeaw',
        'deviceId': _device,
        'name': 'Fixture PC',
        'agents': ['codex', 'personal'],
        'online': true,
        'scopes': ['presence:publish'],
        'expiresAt': expires,
        'runs': [],
        'lastSeenAt': 1000,
      });
      final proof = await _seal(['capabilities'], {'personal': true});
      final posts = <_Map>[];
      final api = DenClient(
        _uri,
        token: 'fixture',
        client: MockClient((request) async {
          final route = request.url.path;
          if (route.endsWith('/services')) {
            return _response({
              'v': 1,
              'available': ['commands:execute'],
              'services': [
                {
                  'scope': 'commands:execute',
                  'grantId': _grant,
                  'expiresAt': expires,
                },
              ],
            });
          }
          expect(route, '/v1/codeaw/devices/$_device/commands');
          if (request.method == 'POST') {
            expect(request.body, isNot(contains('private prompt')));
            expect(request.body, isNot(contains(_key)));
            final data = jsonDecode(request.body) as _Map;
            posts.add(data);
            return _response({'v': 1, 'grantId': _grant, 'key': data['key']});
          }
          final key = posts.firstOrNull?['key'] as String?;
          return _response({
            'v': 1,
            'grantId': _grant,
            'proof': proof,
            'commands': [
              if (key != null)
                {
                  'key': key,
                  'kind': 'create',
                  'delivery': 'accepted',
                  'runId': _id,
                  'result': {
                    'revision': 3,
                    'state': 'waiting',
                    'box': await _seal(
                      ['result', key, _id, 3, 'waiting'],
                      {
                        'question': {
                          'kind': 'permission',
                          'prompt': 'read time',
                          'destination': 'https://provider.invalid · fake',
                          'requestId': _request,
                          'operationId': _id,
                          'digest': '1' * 64,
                          'revision': 1,
                          'expiresAt': expires,
                        },
                      },
                    ),
                  },
                },
            ],
          });
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CodeawServicesPanel(api: api, device: device),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('connected-tasks')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('task-key')), _key);
      await tester.tap(find.text('驗證金鑰'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('executor-true')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Personal Agent · 文字模式').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('task-prompt')),
        'private prompt',
      );
      await tester.tap(find.text('派工'));
      await tester.pumpAndSettle();
      expect(posts.single['resource'], 'personal');
      expect(posts.single['kind'], 'create');
      expect(find.text('待辦'), findsOneWidget);
      await tester.tap(find.text('檢查工具請求'));
      await tester.pumpAndSettle();
      expect(find.textContaining('https://provider.invalid'), findsOneWidget);
      expect(posts, hasLength(1));
      await tester.tap(find.text('僅此一次'));
      await tester.pumpAndSettle();
      expect(posts.last['kind'], 'approve');
      expect(posts.last['expectedRevision'], 3);
      expect(posts.last['resource'], _id);
      expect(posts.last['key'], isNot(posts.first['key']));
      await tester.pumpWidget(const SizedBox());
    },
  );
}
