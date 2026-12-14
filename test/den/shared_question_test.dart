import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/core/den/shared_question.dart';
import 'package:tako/core/providers/providers.dart';
import 'package:tako/ui/den/memory_collections.dart';

const grant = 'aaaaaaaaaaaaaaaaaaaaa',
    device = 'ddddddddddddddddddddd',
    collection = 'ccccccccccccccccccccc';
const id = 'abb6e20f-0945-4a50-a117-335e303d3457';
const selection = {
  'grantId': grant,
  'deviceId': device,
  'id': id,
  'expected': 1,
  'kind': 'preference',
  'value': 'Use brief examples',
};
final provider = ProviderConfig(
  id: 'test',
  displayName: 'Fixture',
  apiType: ApiType.responses,
  baseUrl: 'https://model.test/v1',
  model: 'sample-v2',
);
final expires = DateTime.now().millisecondsSinceEpoch + 120000;
const identity = {'v': 1, 'deviceId': device, 'grantId': grant};
http.Response response(Object data) => http.Response(
  jsonEncode(data),
  200,
  headers: {'content-type': 'application/json'},
);
DenClient client(MockClientHandler handler) => DenClient(
  Uri.parse('https://den.test'),
  token: 'test',
  client: MockClient(handler),
);

class _Adapter implements ProviderAdapter {
  final calls = <ChatRequest>[];
  @override
  Stream<ProviderEvent> send(
    ChatRequest request, {
    required CancelToken cancel,
  }) async* {
    calls.add(request);
    yield const TextDelta('Response');
    yield const Done('stop');
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancel}) async => [];
}

void main() {
  final cases = <String, Map<String, Object?>>{
    'valid': {},
    'not linked': {'linked': false},
    'stale': {'revision': 2},
    'removed': {'value': null},
    'mismatch': {'value': 'Other'},
    'identity': {'kind': 'identity'},
    'expired': {},
    'revoked after dispatch': {},
  };
  for (final entry in cases.entries) {
    test('shared question with ${entry.key} context', () async {
      final adapter = _Adapter();
      var requests = 0;
      final api = client((request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/v1/codeaw/devices/$device/memory');
        if (++requests == 2 && entry.key == 'revoked after dispatch') {
          return http.Response('', 403);
        }
        return response({
          ...identity,
          'expiresAt': entry.key == 'expired' ? 1 : expires,
          'records': [
            {
              'id': id,
              'revision': 1,
              'kind': 'preference',
              'value': selection['value'],
              'linked': true,
              ...entry.value,
            },
            {'id': 'another', 'value': 'Never include this'},
          ],
        });
      });
      addTearDown(api.close);
      final prepared = SharedContextQuestion(
        provider: provider,
        adapterFor: (_) async => adapter,
        api: api,
        selection: selection,
      );
      expect(prepared.destination, 'https://model.test · sample-v2');
      expect(adapter.calls, isEmpty);
      if (entry.key == 'valid') {
        expect(await prepared.send('Question', () => true), 'Response');
        expect(requests, 2);
        final call = adapter.calls.single;
        expect(call.tools, isEmpty);
        expect(call.builtInWebSearch, isFalse);
        expect(call.cachePrompt, isFalse);
        expect(call.systemPrompt, isNot(contains('Use brief')));
        expect(jsonDecode(call.messages.single.text), {
          'question': 'Question',
          'sharedContext': {'kind': 'preference', 'value': selection['value']},
        });
        await expectLater(
          prepared.send('Question', () => true),
          throwsFormatException,
        );
        expect(adapter.calls, hasLength(1));
      } else {
        await expectLater(
          prepared.send('Question', () => true),
          throwsFormatException,
        );
        expect(
          adapter.calls,
          hasLength(entry.key == 'revoked after dispatch' ? 1 : 0),
        );
      }
    });
  }
  testWidgets(
    'explicitly confirm deletion of a detached collection, bound to its generation',
    (tester) async {
      // Streamed HTTP crosses the Flutter test clock (as in the artifact fixtures).
      Future<void> settle() async {
        for (var i = 0; i < 10; ++i) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      final mutations = <Object>[];
      final api = client((request) async {
        expect(
          request.url.path,
          '/v1/codeaw/devices/$device/memory/collections',
        );
        expect(request.followRedirects, isFalse);
        if (request.method == 'POST') {
          mutations.add(jsonDecode(request.body) as Map<String, Object?>);
          return response({
            ...identity,
            'collectionId': collection,
            'action': 'erase',
          });
        }
        return response({
          ...identity,
          'collections': [
            if (mutations.isEmpty)
              {
                'collectionId': collection,
                'generation': 4,
                'count': 2,
                'attached': false,
                'lastDeviceId': device,
              },
          ],
        });
      });
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: MemoryCollections(
            api: api,
            grantId: grant,
            device: CodeawDevice.fromJson({
              'deviceId': device,
              'name': 'PC',
              'type': 'codeaw',
              'expiresAt': expires,
              'scopes': ['presence:publish'],
              'agents': [],
              'runs': [],
            }),
          ),
        ),
      );
      await settle();
      expect(find.text('重新連結'), findsOneWidget);
      await tester.tap(find.text('永久刪除'));
      await settle();
      expect(mutations, isEmpty);
      await tester.tap(find.text('取消'));
      await settle();
      expect(mutations, isEmpty);
      await tester.tap(find.text('永久刪除'));
      await settle();
      await tester.tap(find.text('確認永久刪除'));
      await settle();
      expect(mutations.single, {
        'v': 1,
        'grantId': grant,
        'expected': 4,
        'action': 'erase',
        'collectionId': collection,
      });
      expect(find.text('永久刪除'), findsNothing);
    },
  );
}
