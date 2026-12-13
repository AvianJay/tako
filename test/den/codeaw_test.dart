import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/l10n/gen/app_localizations.dart';
import 'package:tako/ui/den/codeaw_screen.dart';

const _device = 'd12345678901234567890';
const _alias = '2f317335-be90-4169-9dfb-e0f7cb7c4c26';
const _link = 'tako://codeaw/$_device/runs/$_alias';
const _run = {
  'id': _alias,
  'kind': 'scheduled',
  'state': 'running',
  'revision': 2,
};
const _detail = {..._run, 'attempt': 1, 'createdAt': 1000, 'updatedAt': 2000};
Map<String, Object?> _snapshot({String state = 'running', int revision = 2}) =>
    {
      'type': 'codeaw',
      'name': 'Studio',
      'deviceId': _device,
      'agents': ['codex'],
      'online': false,
      'lastSeenAt': 1000,
      'expiresAt': DateTime.now()
          .add(const Duration(days: 1))
          .millisecondsSinceEpoch,
      'scopes': ['presence:publish', 'runs:publish'],
      'runs': [
        {..._run, 'state': state, 'revision': revision},
      ],
    };

class _Viewer implements CodeawApi {
  final notices = StreamController<void>.broadcast();
  var devices = [CodeawDevice.fromJson(_snapshot())];
  int detailCalls = 0;
  int revokeCalls = 0;
  bool? consent;
  bool cancelled = false;
  bool denied = false;

  @override
  Future<List<CodeawDevice>> codeawDevices() async {
    if (denied) throw const DenException('unauthorized', 'sensitive message');
    return devices;
  }

  @override
  Future<CodeawRun> codeawDetail(CodeawRef ref) async {
    detailCalls++;
    return CodeawRun.fromJson(_device, _detail, detailed: true);
  }

  @override
  Future<CodeawPair> pairCodeaw(String name, {required bool shareRuns}) async {
    consent = shareRuns;
    return CodeawPair(
      'ABCD-EFGH-2345',
      DateTime.now().add(const Duration(minutes: 5)),
    );
  }

  @override
  Future<void> revokeCodeaw(String deviceId) async {
    revokeCalls++;
    expect(deviceId, _device);
    devices = [];
  }

  @override
  Stream<void> codeawNotices(Future<void> cancel) {
    unawaited(cancel.then((_) => cancelled = true));
    return notices.stream;
  }
}

void main() {
  test('pair scope must match the consent and aliases must be unique', () {
    expect(
      () => CodeawPair.fromJson({
        'v': 1,
        'code': 'ABCD-EFGH-2345',
        'expiresAt': 2000,
        'scopes': ['presence:publish', 'runs:publish'],
      }, shareRuns: false),
      throwsFormatException,
    );
    expect(
      () => CodeawDevice.fromJson({
        ..._snapshot(),
        'runs': [_run, _run],
      }),
      throwsFormatException,
    );
  });

  test(
    'only opaque same-session references; links cannot select another server or include credentials',
    () {
      expect(CodeawRef.parse(_link)?.link, _link);
      for (final value in [
        '$_link?token=secret',
        '$_link#topic',
        _link.replaceAll('codeaw/', 'user@codeaw/'),
        _link.replaceAll('codeaw/', 'codeaw:42/'),
        _link.replaceAll(_alias, '..'),
        _link.replaceAll('tako:', 'https:'),
        _link.replaceAll(_device, '%64${_device.substring(1)}'),
      ]) {
        expect(CodeawRef.parse(value), isNull);
      }
    },
  );
  test(
    'repeated wakes, first load and reconnect cannot duplicate a terminal notification',
    () {
      final activity = CodeawActivity();
      final first = CodeawDevice.fromJson(_snapshot());
      final done = CodeawDevice.fromJson(
        _snapshot(state: 'completed', revision: 3),
      );
      expect(activity.update([first]), isEmpty);
      expect(activity.update([done]).single.ref.link, _link);
      expect(activity.update([done]), isEmpty);
      expect(() => activity.update([first]), throwsFormatException);
      expect(activity.update([done]), isEmpty);
      expect(activity.update([]), isEmpty);
      expect(activity.update([done]), isEmpty);
      expect(
        () => CodeawDevice.fromJson({
          ..._snapshot(),
          'scopes': ['presence:publish'],
        }),
        throwsFormatException,
      );
      expect(
        () => CodeawDevice.fromJson({
          ..._snapshot(),
          'agents': ['terminal'],
        }),
        throwsFormatException,
      );
    },
  );
  test(
    'only fresh attention changes notify; attention must match lifecycle',
    () {
      final activity = CodeawActivity();
      CodeawDevice waiting(String attention, int revision) =>
          CodeawDevice.fromJson({
            ..._snapshot(),
            'runs': [
              {
                ..._run,
                'revision': revision,
                'state': 'waiting',
                'attention': attention,
              },
            ],
          });
      activity.update([CodeawDevice.fromJson(_snapshot())]);
      expect(
        activity.update([waiting('approval', 3)]).single.attention,
        'approval',
      );
      expect(activity.update([waiting('approval', 3)]), isEmpty);
      expect(activity.update([waiting('approval', 4)]), isEmpty);
      expect(activity.update([waiting('input', 5)]).single.attention, 'input');
      expect(() => waiting('quota', 6), throwsFormatException);
    },
  );

  test(
    'typed viewer uses only scoped paths, verifies detail identity and does not follow redirects',
    () async {
      final calls = <String>[];
      final client = DenClient(
        Uri.parse('https://den.test'),
        token: 'tako_test',
        client: MockClient((request) async {
          expect(request.headers['authorization'], 'Bearer tako_test');
          expect(request.followRedirects, isFalse);
          calls.add('${request.method} ${request.url.path}');
          http.Response json(Object value) =>
              http.Response(jsonEncode(value), 200);
          switch (request.url.path) {
            case '/v1/codeaw/devices':
              return json({
                'v': 1,
                'devices': [_snapshot()],
              });
            case '/v1/codeaw/codes':
              expect(jsonDecode(request.body), {
                'v': 1,
                'name': 'Studio',
                'shareRuns': false,
              });
              return json({
                'v': 1,
                'code': 'ABCD-EFGH-2345',
                'expiresAt': 2000,
                'scopes': ['presence:publish'],
              });
            case '/v1/codeaw/devices/$_device/runs/$_alias':
              return json({
                'v': 1,
                'deviceId': 'z12345678901234567890',
                'run': _detail,
              });
            case '/v1/codeaw/devices/$_device':
              return json({'v': 1, 'ok': true});
          }
          fail('unexpected route');
        }),
      );
      addTearDown(client.close);
      final list = await client.codeawDevices();
      expect(list.single.runs.single.state, 'running');
      expect(
        (await client.pairCodeaw('Studio', shareRuns: false)).code,
        'ABCD-EFGH-2345',
      );
      await expectLater(
        client.codeawDetail(list.single.runs.single.ref),
        throwsFormatException,
      );
      await client.revokeCodeaw(_device);
      await expectLater(client.revokeCodeaw('../admin'), throwsFormatException);
      expect(calls, [
        'GET /v1/codeaw/devices',
        'POST /v1/codeaw/codes',
        'GET /v1/codeaw/devices/$_device/runs/$_alias',
        'DELETE /v1/codeaw/devices/$_device',
      ]);
    },
  );

  Future<_Viewer> open(WidgetTester tester) async {
    final api = _Viewer();
    addTearDown(api.notices.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: CodeawScreen(api: api, server: Uri.parse('https://den.test')),
      ),
    );
    await tester.pumpAndSettle();
    return api;
  }

  testWidgets(
    'offline is not cancelled; detail is fetched only on demand, hidden after access loss',
    (tester) async {
      final api = await open(tester);
      expect(find.textContaining('Offline'), findsOneWidget);
      expect(find.text('Running'), findsOneWidget);
      expect(api.detailCalls, 0);
      await tester.tap(find.byKey(const ValueKey(_link)));
      await tester.pumpAndSettle();
      expect(api.detailCalls, 1);
      expect(find.text('Run details'), findsOneWidget);
      api.denied = true;
      api.notices.add(null);
      await tester.pumpAndSettle();
      expect(find.text('Run details'), findsNothing);
      expect(find.text('Studio'), findsNothing);
      expect(find.textContaining('sensitive'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(api.cancelled, isTrue);
    },
  );

  testWidgets(
    'pairing defaults to availability only and is a separate device grant',
    (tester) async {
      final api = await open(tester);
      await tester.tap(find.byKey(const ValueKey('codeaw-pair')));
      await tester.pumpAndSettle();
      expect(api.consent, isNull);
      await tester.tap(find.byKey(const ValueKey('codeaw-confirm')));
      await tester.pumpAndSettle();
      expect(api.consent, isFalse);
      expect(find.text('ABCD-EFGH-2345'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'revoke requires confirmation and removes the selected projection',
    (tester) async {
      final api = await open(tester);
      await tester.ensureVisible(find.text('Revoke access'));
      await tester.tap(find.text('Revoke access'));
      await tester.pumpAndSettle();
      expect(api.revokeCalls, 0);
      await tester.tap(find.byKey(const ValueKey('codeaw-revoke-confirm')));
      await tester.pumpAndSettle();
      expect(api.revokeCalls, 1);
      expect(find.text('No paired computers.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
