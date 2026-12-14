import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/codeaw_commands.dart';
import 'package:tako/core/den/codeaw_receipts.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/ui/den/codeaw_services_panel.dart';
import 'package:tako/ui/den/codeaw_tasks_screen.dart';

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
  late Directory receipts;
  setUp(() {
    receipts = Directory.systemTemp.createTempSync('tako-receipt-test-');
    final original = CodeawReceipts.directory;
    CodeawReceipts.directory = () async => receipts;
    addTearDown(() {
      CodeawReceipts.directory = original;
      receipts.deleteSync(recursive: true);
    });
  });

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
            return _response({
              'v': 1,
              'grantId': _grant,
              'key': data['key'],
              'delivery': 'pending',
              'deliveryRevision': 1,
            });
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

  test(
    'receipt is protected, serialized, and scoped to login, target and grant',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final api = DenClient(_uri, token: 'private-token');
      addTearDown(api.close);
      final journal = await CodeawReceipts.open(api);
      final tasks = CodeawTasks(api, _device, _grant, _key);
      final envelope = await tasks.prepare(
        key: _request,
        kind: 'create',
        resource: 'personal',
        expectedRevision: 0,
        expiresAt: DateTime.now().millisecondsSinceEpoch + 60000,
        content: {'prompt': 'sensitive text'},
      );
      final receipt = CodeawReceipt(_device, envelope);
      final another = CodeawReceipt(_device, {...envelope, 'key': _id});
      final first = journal.reserve(receipt);
      final competing = journal.reserve(another);
      await first;
      await expectLater(competing, throwsStateError);
      final stored = receipts.listSync().single as File;
      final encoded = latin1.decode(stored.readAsBytesSync());
      for (final secret in [
        _request,
        _grant,
        _device,
        'sensitive text',
        envelope['box'] as String,
        _key,
        'private-token',
      ]) {
        expect(encoded, isNot(contains(secret)));
        expect(stored.path, isNot(contains(secret)));
      }
      expect(jsonEncode(receipt), isNot(contains(envelope['box'])));
      expect(
        (await (await CodeawReceipts.open(api)).pending(_device))?.key,
        _request,
      );
      final other = await CodeawReceipts.open(api.withToken('other'));
      expect(await other.pending(_device), isNull);
      expect(await journal.pending('b' * 21), isNull);
      final rotated = CodeawTasks(api, _device, 'g' * 21, _key);
      final row = {...envelope, 'delivery': 'pending', 'deliveryRevision': 1};
      CodeawCommandPage page(_Map data) =>
          (personal: true, items: [data], observedAt: null);
      expect(await journal.inspect(rotated, page(row)), isNotNull);
      expect(
        await journal.inspect(tasks, page({...row, 'expectedRevision': 3})),
        isNotNull,
      );
      expect(
        await journal.inspect(tasks, page({...row, 'deliveryRevision': 8})),
        isNotNull,
      );
      expect(await journal.inspect(tasks, page(row)), isNull);
      await journal.reserve(another);
      await journal.resolve(receipt);
      expect((await journal.pending(_device))?.key, _id);
      final damaged = stored.readAsBytesSync();
      damaged[0] ^= 1;
      stored.writeAsBytesSync(damaged, flush: true);
      await expectLater(journal.pending(_device), throwsA(anything));
      await expectLater(journal.reserve(receipt), throwsA(anything));
    },
  );

  test(
    'app startup and reconnect use GET only and retain uncertainty across denial and missing rows',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final proof = await _seal(['capabilities'], {'personal': true});
      final methods = <String>[];
      var denied = true;
      var present = false;
      final expires = DateTime.now().millisecondsSinceEpoch - 100;
      final header = <String, Object?>{
        'v': 1,
        'grantId': _grant,
        'key': _request,
        'kind': 'create',
        'resource': 'personal',
        'expectedRevision': 0,
        'expiresAt': expires,
      };
      final api = DenClient(
        _uri,
        token: 'fixture',
        client: MockClient((request) async {
          methods.add(request.method);
          if (denied) return http.Response('{}', 403);
          return _response({
            'v': 1,
            'grantId': _grant,
            'proof': proof,
            'observedAt': expires + 1,
            'commands': [
              if (present)
                {...header, 'delivery': 'accepted', 'deliveryRevision': 3},
            ],
          });
        }),
      );
      addTearDown(api.close);
      final journal = await CodeawReceipts.open(api);
      await journal.reserve(CodeawReceipt(_device, header));
      await const FlutterSecureStorage().write(
        key: await CodeawReceipts.secretKey(api, _device, _grant),
        value: _key,
      );
      await CodeawReceipts.recover(api);
      expect((await journal.pending(_device))?.key, _request);
      denied = false;
      await CodeawReceipts.recover(api);
      expect((await journal.pending(_device))?.key, _request);
      present = true;
      await CodeawReceipts.recover(api);
      expect(await journal.pending(_device), isNull);
      await CodeawReceipts.recover(api);
      expect(methods, ['GET', 'GET', 'GET']);
    },
  );

  for (final lateReceipt in [true, false]) {
    testWidgets(
      'lost ACK, offline reopen, reconnect and ${lateReceipt ? "late receipt" : "manual unlock"} never POST twice',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({});
        await tester.binding.setSurfaceSize(const Size(380, 1100));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final expires = DateTime.now().millisecondsSinceEpoch + 720000;
        final device = CodeawDevice.fromJson({
          'type': 'codeaw',
          'deviceId': _device,
          'name': 'Test computer',
          'agents': ['personal'],
          'online': true,
          'scopes': ['presence:publish'],
          'expiresAt': expires,
          'runs': [],
          'lastSeenAt': 1000,
        });
        final proof = await _seal(['capabilities'], {'personal': true});
        final posts = <_Map>[];
        var offline = false;
        var afterDeadline = false;
        String? writeAhead;
        late CodeawReceipts journal;
        final api = DenClient(
          _uri,
          token: 'fixture',
          client: MockClient((request) async {
            if (request.method == 'POST') {
              posts.add(jsonDecode(request.body) as _Map);
              writeAhead = (await journal.pending(_device))?.key;
              throw http.ClientException('ACK lost');
            }
            if (offline) throw http.ClientException('offline');
            final key = posts.firstOrNull?['key'] as String?;
            return _response({
              'v': 1,
              'grantId': _grant,
              'proof': proof,
              'observedAt': afterDeadline ? expires - 1 : expires - 720000,
              'commands': [
                if (key != null && lateReceipt && afterDeadline)
                  {
                    ...posts.first,
                    'runId': _id,
                    'delivery': 'expired',
                    'deliveryRevision': 3,
                    'result': {
                      'revision': 4,
                      'state': 'completed',
                      'box': await _seal(
                        ['result', key, _id, 4, 'completed'],
                        {'text': 'actual result'},
                      ),
                    },
                  },
              ],
            });
          }),
        );
        addTearDown(api.close);
        await const FlutterSecureStorage().write(
          key: await CodeawReceipts.secretKey(api, _device, _grant),
          value: _key,
        );
        journal = await CodeawReceipts.open(api);
        Future<void> open() async {
          await tester.pumpWidget(
            MaterialApp(
              home: CodeawTasksScreen(
                api: api,
                device: device,
                grantId: _grant,
                expiresAt: expires,
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        Future<void> refresh() async {
          await tester.pump(const Duration(seconds: 6));
          await tester.pumpAndSettle();
        }

        await open();
        await tester.tap(find.byKey(const ValueKey('executor-true')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Personal Agent · 文字模式').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('task-prompt')),
          'do this once',
        );
        await tester.tap(find.text('派工'));
        await tester.pumpAndSettle();
        expect(writeAhead, posts.single['key']);
        expect(find.textContaining('尚未確認送達'), findsOneWidget);
        expect(find.text('核對後解除派工鎖'), findsNothing);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '派工'))
              .onPressed,
          isNull,
        );
        await tester.pumpWidget(const SizedBox());
        offline = true;
        await open();
        expect(find.textContaining('尚未確認送達'), findsOneWidget);
        expect((await journal.pending(_device))?.key, posts.single['key']);
        offline = false;
        await refresh();
        expect(find.text('派工'), findsOneWidget);
        expect(find.text('核對後解除派工鎖'), findsNothing);
        afterDeadline = true;
        await refresh();
        if (lateReceipt) {
          expect(find.text('actual result'), findsOneWidget);
          expect(find.textContaining('尚未確認送達'), findsNothing);
          expect(find.text('核對後解除派工鎖'), findsNothing);
        } else {
          expect(find.textContaining('投遞期限已過'), findsOneWidget);
          await tester.tap(find.text('核對後解除派工鎖'));
          await tester.pumpAndSettle();
          expect(find.textContaining('不會取消或重送'), findsOneWidget);
          await tester.tap(find.text('保留'));
          await tester.pumpAndSettle();
          expect(await journal.pending(_device), isNotNull);
          await tester.tap(find.text('核對後解除派工鎖'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('已核對，解除'));
          await tester.pumpAndSettle();
          expect(find.textContaining('投遞期限已過'), findsNothing);
        }
        expect(await journal.pending(_device), isNull);
        expect(posts, hasLength(1));
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
