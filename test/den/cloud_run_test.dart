import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/app/app.dart';
import 'package:tako/app/app_controller.dart';
import 'package:tako/core/chat/message.dart';
import 'package:tako/core/den/den_account.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/data/database.dart';
import 'package:tako/platform/services.dart';
import 'package:tako/ui/den/den_screen.dart';

final class _Services extends PlatformServices {
  final secrets = <String, String>{};

  @override
  Future<String?> readSecret(String reference) async => secrets[reference];

  @override
  Future<void> writeSecret(String reference, String? value) async {
    if (value == null) {
      secrets.remove(reference);
    } else {
      secrets[reference] = value;
    }
  }
}

/// A Den that answers chats itself: sync, cloud runs and their events,
/// which the test sends.
final class _CloudDen {
  final records = <String, Map<String, Object?>>{};
  var seq = 0;
  final runRequests = <Map<String, Object?>>[];
  final stops = <String>[];
  final runs = <String, Map<String, Object?>>{};
  final _runEvents = <String, StreamController<String>>{};
  final now = DateTime.utc(2026, 12, 6, 1).toIso8601String();

  late final client = MockClient.streaming(_handle);

  Map<String, Object?> get user => {
    'id': 'u1',
    'username': 'ana',
    'displayName': 'Ana',
    'role': 'user',
    'permissions': {'cloudRuns': true, 'ownConnectors': true},
  };

  /// Sends a live event of run [id] to whoever follows it.
  void emit(String id, String event, Object data) =>
      _runEvents[id]!.add('event: $event\ndata: ${jsonEncode(data)}\n\n');

  /// Stores [message] as a run does, moving its conversation to it.
  void store(Map<String, Object?> message) {
    final conversationId = message['conversationId']! as String;
    final conversation = records['conversations/$conversationId']!;
    records['messages/${message['id']}'] = {
      'collection': 'messages',
      'id': message['id'],
      'version': 1,
      'seq': ++seq,
      'updatedAt': now,
      'deviceId': 'den',
      'data': message,
    };
    records['conversations/$conversationId'] = {
      ...conversation,
      'version': (conversation['version']! as int) + 1,
      'seq': ++seq,
      'deviceId': 'den',
      'data': {
        ...(conversation['data']! as Map),
        'activeLeafId': message['id'],
      },
    };
  }

  Future<http.StreamedResponse> _handle(
    http.BaseRequest request,
    http.ByteStream body,
  ) async {
    http.StreamedResponse json(Object value, [int status = 200]) =>
        http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(value))),
          status,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
    final text = await body.bytesToString();
    final path = request.url.path;
    switch ((request.method, path)) {
      case ('GET', '/v1/info'):
        return json({
          'name': 'Home Den',
          'version': '0.3.0',
          'setupRequired': false,
          'registration': 'invite',
          'passwordLogin': true,
          'oauth': <Object?>[],
          'features': ['sync', 'gateway', 'runs', 'connectors', 'web_fetch'],
        });
      case ('POST', '/v1/auth/login'):
        return json({
          'token': 'tako_phone',
          'device': {'id': 'phone', 'name': 'Phone'},
          'user': user,
        });
      case ('POST', '/v1/auth/logout'):
        return json({'ok': true});
      case ('GET', '/v1/me'):
        return json({'user': user, 'seq': seq});
      case ('GET', '/v1/models'):
        return json({
          'object': 'list',
          'data': [
            {'id': 'openai/gpt-5.5', 'object': 'model'},
          ],
        });
      case ('GET', '/v1/connectors'):
        return json({
          'connectors': [
            {
              'id': 'k1',
              'name': 'github',
              'displayName': 'GitHub',
              'auth': 'oauth',
              'enabled': true,
              'ready': false,
              'source': 'user',
              'oauth': {'connected': false},
            },
          ],
        });
      case ('GET', '/v1/events'):
        // No live account events here; runs report on their own stream.
        return json({
          'error': {'code': 'unavailable', 'message': 'No events.'},
        }, 503);
      case ('POST', '/v1/sync/push'):
        final changes = (jsonDecode(text) as Map)['changes'] as List;
        final results = <Object?>[];
        for (final change in changes.cast<Map<String, Object?>>()) {
          final key = '${change['collection']}/${change['id']}';
          final version = (records[key]?['version'] as int?) ?? 0;
          final head = {'collection': change['collection'], 'id': change['id']};
          if (version != change['baseVersion']) {
            results.add({
              ...head,
              'status': 'conflict',
              'current': records[key],
            });
            continue;
          }
          records[key] = {
            ...head,
            'version': version + 1,
            'seq': ++seq,
            'updatedAt': now,
            'deviceId': 'phone',
            if (change['deleted'] == true)
              'deleted': true
            else
              'data': change['data'],
          };
          results.add({
            ...head,
            'status': 'ok',
            'version': version + 1,
            'seq': seq,
          });
        }
        return json({'seq': seq, 'results': results});
      case ('GET', '/v1/sync/pull'):
        final since = int.parse(request.url.queryParameters['since'] ?? '0');
        final changes =
            records.values.where((r) => (r['seq']! as int) > since).toList()
              ..sort((a, b) => (a['seq']! as int).compareTo(b['seq']! as int));
        return json({'changes': changes, 'seq': seq, 'more': false});
      case ('POST', '/v1/runs'):
        final data = jsonDecode(text) as Map<String, Object?>;
        runRequests.add(data);
        final id = 'r${runRequests.length}';
        final run = runs[id] = {
          'id': id,
          'conversationId': data['conversationId'],
          'parentId': data['parentId'],
          'model': data['model'],
          'status': 'running',
          'title': 'Tides',
          'activity': 'thinking',
          'steps': 1,
          'toolCalls': 0,
          'createdAt': now,
        };
        _runEvents[id] = StreamController<String>.broadcast();
        return json(run, 202);
      case ('GET', '/v1/runs'):
        final active = request.url.queryParameters['active'] == '1';
        return json({
          'runs': [
            for (final run in runs.values.toList().reversed)
              if (!active || run['status'] == 'running') run,
          ],
        });
    }
    final parts = request.url.pathSegments;
    if (parts.length == 4 && parts[1] == 'runs' && runs[parts[2]] != null) {
      final id = parts[2];
      if (parts[3] == 'events') {
        return http.StreamedResponse(
          _runEvents[id]!.stream.map(utf8.encode),
          200,
          headers: {'content-type': 'text/event-stream'},
        );
      }
      if (parts[3] == 'stop' && request.method == 'POST') {
        stops.add(id);
        return json(
          runs[id]!
            ..['status'] = 'stopped'
            ..['activity'] = null,
        );
      }
    }
    return json({
      'error': {'code': 'not_found', 'message': path},
    }, 404);
  }
}

/// Lets HTTP, streams and the database do their work between frames.
Future<void> _settle(WidgetTester tester, [int rounds = 8]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  testWidgets('answers Den chats on the server and follows them live', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final den = _CloudDen();
    final database = AppDatabase(NativeDatabase.memory());
    final controller = AppController(
      titleGenerator: (_, _, _) async => null,
      database: database,
      services: _Services(),
      promptTemplate: 'You are {{app_name}}.',
      denClientFactory: (server, token) =>
          DenClient(server, token: token, client: den.client),
    );
    await tester.runAsync(() async {
      await controller.initialize();
      await controller.updateAppearance(language: const Locale('en'));
      await controller.den.signInWithPassword(
        Uri.parse('https://den.example.com'),
        'ana',
        'secret-password',
      );
    });
    expect(controller.den.cloudAvailable, isTrue);
    expect(controller.den.answersOnServer, isTrue);
    expect(controller.selectedProvider?.id, DenAccount.providerId);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: const TakoApp(),
      ),
    );
    await _settle(tester);

    // Sending pushes the chat, then asks the server to answer it.
    await tester.runAsync(() => controller.send('When is high tide?'));
    await _settle(tester);
    final conversation = controller.conversation!;
    final question = controller.messages.single;
    expect(den.records.keys, contains('messages/${question.id}'));
    expect(den.records.keys, contains('conversations/${conversation.id}'));
    expect(den.runRequests.single, {
      'conversationId': conversation.id,
      'parentId': question.id,
      'model': 'openai/gpt-5.5',
      'generateTitle': true,
      'tools': isA<bool>(),
    });
    expect(controller.isGenerating, isFalse);
    expect(controller.remoteRunning, isTrue);
    expect(controller.den.runningIn(conversation.id), isTrue);
    expect(find.byKey(const ValueKey('composer-stop')), findsOneWidget);
    expect(find.byKey(const ValueKey('den-run-status')), findsOneWidget);

    // The reply shows while the server writes it.
    final run = den.runs['r1']!;
    den
      ..emit('r1', 'snapshot', {'run': run, 'partial': null})
      ..emit('r1', 'delta', {'messageId': 'a1', 'text': 'High tide '});
    await _settle(tester, 4);
    expect(controller.visibleMessages.last.id, 'a1');
    expect(controller.visibleMessages.last.status, MessageStatus.streaming);
    expect(controller.liveResponse.value?.text, 'High tide ');
    expect(find.byKey(const ValueKey('den-run-status')), findsNothing);
    expect(find.byKey(const ValueKey('message-bubble-a1')), findsOneWidget);

    // Once stored and synced, the message is an ordinary one.
    final answer = {
      'id': 'a1',
      'conversationId': conversation.id,
      'parentId': question.id,
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'High tide is at 9:00.'},
      ],
      'createdAt': den.now,
      'timezoneOffsetMinutes': 480,
      'providerId': 'tako-den',
      'model': 'openai/gpt-5.5',
      'status': 'done',
      'contextEnvelope': null,
    };
    den
      ..store(answer)
      ..emit('r1', 'message', {'message': answer})
      ..emit('r1', 'end', {
        'run': {...run, 'status': 'done', 'activity': null, 'leafId': 'a1'},
      });
    await _settle(tester, 12);
    expect(controller.remoteRunning, isFalse);
    expect(controller.messages.map((m) => m.id), contains('a1'));
    expect(controller.conversation!.activeLeafId, 'a1');
    expect(controller.remoteReply, isNull);
    expect(controller.visibleMessages.last.text, 'High tide is at 9:00.');
    expect(find.byKey(const ValueKey('composer-stop')), findsNothing);

    // A second question can be stopped from the phone.
    await tester.runAsync(() => controller.send('And tomorrow?'));
    await _settle(tester);
    expect(den.runRequests, hasLength(2));
    expect(den.runRequests.last['parentId'], controller.messages.last.id);
    expect(den.runRequests.last, isNot(contains('generateTitle')));
    expect(controller.remoteRunning, isTrue);
    await tester.tap(find.byKey(const ValueKey('composer-stop')));
    await _settle(tester, 4);
    expect(den.stops, ['r2']);
    den.emit('r2', 'end', {'run': den.runs['r2']!});
    await _settle(tester, 6);
    expect(controller.remoteRunning, isFalse);
    expect(controller.remoteReply, isNull);

    // The Den screen lists the tasks and connectors.
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .push(MaterialPageRoute<void>(builder: (_) => const DenScreen())),
    );
    await _settle(tester);
    expect(find.byKey(const ValueKey('den-cloud')), findsOneWidget);
    final list = find
        .descendant(
          of: find.byType(DenScreen),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('den-task-r1')),
      200,
      scrollable: list,
    );
    expect(find.byKey(const ValueKey('den-task-r2')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('den-connector-k1')),
      200,
      scrollable: list,
    );
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Sign in on the web'), findsOneWidget);

    // Turning it off answers on this device again.
    await tester.ensureVisible(find.byKey(const ValueKey('den-cloud')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('den-cloud')));
    await _settle(tester, 2);
    expect(controller.den.answersOnServer, isFalse);
    expect(
      await tester.runAsync(() => controller.settings.getString('den.cloud')),
      'off',
    );
    expect(tester.takeException(), isNull);

    await tester.runAsync(controller.den.signOut);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(database.close);
  });
}
