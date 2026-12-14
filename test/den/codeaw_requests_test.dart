import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/automation/automation_capability.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/codeaw_phone.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/core/permissions/permission_gate.dart';
import 'package:tako/core/providers/cancel_token.dart';
import 'package:tako/core/shortcuts/shortcuts_capability.dart';
import 'package:tako/core/tools/shortcut_tools.dart';
import 'package:tako/core/tools/tool_registry.dart';
import 'package:tako/data/audit_repository.dart';
import 'package:tako/data/database.dart';
import 'package:tako/ui/den/codeaw_requests_screen.dart';

const _device = 'd12345678901234567890';
const _grant = 'm12345678901234567890';
const _id = 'ce71e190-bd59-4666-83ca-10ae593cb2e2';
final _secret = List.filled(32, 9);
final _key = base64Url.encode(_secret).replaceAll('=', '');
typedef _Map = Map<String, Object?>;

class _WidgetAudit extends Fake implements AuditRepository {
  @override
  Future<int> start({
    required String conversationId,
    required String messageId,
    required String toolCallId,
    required String toolName,
    required String arguments,
    required RiskLevel risk,
  }) async => 1;
  @override
  Future<void> finish(
    int id, {
    required String decision,
    required String resultSummary,
    required bool isError,
  }) async {}
}

class _Automation extends UnavailableAutomation {
  int notices = 0;
  @override
  bool get isAvailable => true;
  @override
  Future<bool> requestNotifications() async => true;
  @override
  Future<void> notify(
    String id,
    String title,
    String body, {
    bool waiting = false,
  }) async {
    expect(title, 'Codeaw');
    expect(body, 'Test notice');
    notices++;
  }
}

class _Shortcuts extends UnavailableShortcuts {
  int calls = 0;
  @override
  bool get isAvailable => true;
  @override
  Future<ShortcutResult> run(
    String name, {
    String? input,
    required Duration timeout,
    required CancelToken cancel,
  }) async {
    calls++;
    expect(name, 'Allowed');
    expect(input, isNull);
    return const ShortcutResult(status: 'success', output: 'PRIVATE OUTPUT');
  }
}

class _Fixture {
  _Fixture(this.kind, this.text);
  final String kind, text;
  final expiry = DateTime.now().millisecondsSinceEpoch + 100000;
  final calls = <_Map>[];
  final header = {'v': 1, 'grantId': _grant};
  late final row = {
    'key': _id,
    'revision': 1,
    'state': 'pending',
    'digest': 'a' * 64,
    'expiresAt': expiry,
  };
  bool revoked = false;
  late final api = DenClient(
    Uri.parse('https://den.invalid'),
    token: 'fixture',
    client: MockClient((req) async {
      if (revoked) {
        return http.Response('{"error":{"code":"scope_denied"}}', 403);
      }
      if (req.method == 'GET') {
        final payload = kind == 'connector'
            ? {
                'name': 'notes',
                'origin': 'https://notes.invalid',
                'tool': 'echo',
                'arguments': {'text': 'Review me'},
              }
            : {'box': await _seal()};
        return http.Response(
          jsonEncode({
            ...header,
            'requests': [
              if (calls.isEmpty) {...row, 'payload': payload},
            ],
          }),
          200,
        );
      }
      final data = jsonDecode(req.body) as _Map;
      expect(data['grantId'], _grant);
      if (req.method == 'PUT') {
        return http.Response(jsonEncode({...header, 'ok': true}), 200);
      }
      final complete = req.url.path.endsWith('/complete');
      expect(data['revision'], complete ? 2 : 1);
      expect(data['digest'], row['digest']);
      expect(req.body, isNot(contains('PRIVATE')));
      calls.add(data);
      return http.Response(
        jsonEncode({
          ...header,
          ...row,
          'revision': complete ? 3 : 2,
          'state': complete || kind == 'connector'
              ? 'returned'
              : data['allow'] == true
              ? 'dispatching'
              : 'declined',
        }),
        200,
      );
    }),
  );
  List<int> _aad(String kind) => utf8.encode(
    jsonEncode(['connected:mobile:v1', _device, _grant, kind, _id, expiry]),
  );
  Future<String> _seal() async {
    final value = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode({'kind': kind, 'text': text})),
      secretKey: SecretKey(_secret),
      aad: _aad('request'),
    );
    return base64.encode(value.concatenation());
  }

  Future<_Map> result() async {
    final box = SecretBox.fromConcatenation(
      base64.decode(calls.last['box'] as String),
      nonceLength: 12,
      macLength: 16,
    );
    return jsonDecode(
          utf8.decode(
            await AesGcm.with256bits().decrypt(
              box,
              secretKey: SecretKey(_secret),
              aad: _aad('result'),
            ),
          ),
        )
        as _Map;
  }

  Future<CapabilityRequest> request() async =>
      (await CodeawReview(api, _device, _grant, mobileKey: _key).list()).single;
}

void main() {
  late AppDatabase db;
  late CodeawPhone phone;
  late _Automation platform;
  late _Shortcuts shortcut;
  late PermissionPolicy policy;
  var foreground = true;
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    foreground = true;
    platform = _Automation();
    shortcut = _Shortcuts()..names = ['Allowed'];
    final registry = ToolRegistry(createShortcutTools(shortcut));
    policy = const PermissionPolicy(
      fullPermissions: true,
      skipHighRiskConfirmations: true,
    );
    phone = CodeawPhone(
      tools: () => registry,
      policy: () => policy,
      audit: AuditRepository(db),
      automation: platform,
      names: () => shortcut.names,
      available: () => foreground,
    );
  });
  tearDown(() => db.close());

  test(
    'full local permissions still require a fresh phone decision; the answer and selected file stay out of audit and relay',
    () async {
      for (final kind in ['question', 'attachment']) {
        final f = _Fixture(kind, 'Need input');
        var confirms = 0;
        final answer = {
          kind == 'question' ? 'answer' : 'text': 'PRIVATE CONTENT',
        };
        expect(
          await phone.perform(await f.request(), () async {
            confirms++;
            return answer;
          }),
          'returned',
        );
        expect(confirms, 1);
        expect(await f.result(), answer);
        expect(f.calls, hasLength(2));
        f.api.close();
      }
      final audit = await db.select(db.auditRecords).get();
      expect(audit, hasLength(2));
      expect(audit.toString(), isNot(contains('PRIVATE CONTENT')));
    },
  );
  test(
    'rejection, policy changes, background and revoked leases prevent external side effects',
    () async {
      final f = _Fixture('notify', 'Test notice');
      expect(
        await phone.perform(await f.request(), () async => null),
        'declined',
      );
      expect(platform.notices, 0);
      final r = _Fixture('notify', 'Test notice');
      final item = await r.request();
      r.revoked = true;
      expect(await phone.perform(item, () async => {}), 'unknown');
      expect(platform.notices, 0);
      foreground = false;
      await expectLater(
        phone.perform(item, () async => {}),
        throwsFormatException,
      );
      foreground = true;
      policy = const PermissionPolicy(
        overrides: {'connected_notify': ToolPermission.deny},
      );
      expect(phone.actions, isNot(contains('notify')));
      await expectLater(
        phone.perform(item, () async => {}),
        throwsFormatException,
      );
      f.api.close();
      r.api.close();
    },
  );
  test(
    'notification is submitted once; shortcut must be named locally and its output is not forwarded',
    () async {
      final f = _Fixture('notify', 'Test notice');
      expect(
        await phone.perform(await f.request(), () async => {}),
        'returned',
      );
      expect(platform.notices, 1);
      expect((await f.result())['status'], 'submitted_to_os');
      final bad = _Fixture('shortcut', 'Disabled');
      await expectLater(
        phone.perform(await bad.request(), () async => {}),
        throwsFormatException,
      );
      final ok = _Fixture('shortcut', 'Allowed');
      expect(
        await phone.perform(await ok.request(), () async => {}),
        'returned',
      );
      expect(shortcut.calls, 1);
      expect(await ok.result(), {'status': 'invoked'});
      f.api.close();
      bad.api.close();
      ok.api.close();
    },
  );
  testWidgets(
    'mobile key, question preview and one-time user reply on the foreground page',
    (tester) async {
      final f = _Fixture('question', 'Approve this answer?');
      final device = CodeawDevice.fromJson({
        'type': 'codeaw',
        'name': 'Unit PC',
        'deviceId': _device,
        'agents': [],
        'online': true,
        'lastSeenAt': 1000,
        'expiresAt': f.expiry,
        'scopes': ['presence:publish'],
        'runs': [],
      });
      final executor = CodeawPhone(
        tools: phone.tools,
        policy: phone.policy,
        audit: _WidgetAudit(),
        automation: platform,
        names: phone.names,
        available: () => foreground,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: RequestReviewScreen(
            api: f.api,
            device: device,
            grantId: _grant,
            mobileExpiry: f.expiry,
            phone: executor,
          ),
        ),
      );
      expect(find.text('Approve this answer?'), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('mobile-key')), _key);
      await tester.tap(find.text('開啟手機請求'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看詳情'));
      await tester.pumpAndSettle();
      expect(f.calls, isEmpty);
      await tester.enterText(find.byType(TextField), 'PRIVATE ANSWER');
      await tester.tap(find.text('僅此一次'));
      await tester.pumpAndSettle();
      expect(find.text('已回傳結果。'), findsOneWidget);
      expect(await f.result(), {'answer': 'PRIVATE ANSWER'});
      await tester.pumpWidget(const SizedBox());
      f.api.close();
    },
  );
  testWidgets(
    'connector review discloses origin and arguments before receiving a single approval',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(350, 750));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final f = _Fixture('connector', '');
      final device = CodeawDevice.fromJson({
        'type': 'codeaw',
        'name': 'Unit PC',
        'deviceId': _device,
        'agents': [],
        'online': true,
        'lastSeenAt': 1000,
        'expiresAt': f.expiry,
        'scopes': ['presence:publish'],
        'runs': [],
      });
      await tester.pumpWidget(
        MaterialApp(
          home: RequestReviewScreen(
            api: f.api,
            device: device,
            grantId: _grant,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看詳情'));
      await tester.pumpAndSettle();
      expect(find.textContaining('notes.invalid'), findsOneWidget);
      expect(find.textContaining('Review me'), findsOneWidget);
      expect(f.calls, isEmpty);
      await tester.tap(find.text('僅此一次'));
      await tester.pumpAndSettle();
      expect(f.calls.single['allow'], true);
      expect(find.text('已回傳結果。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      f.api.close();
    },
  );
}
