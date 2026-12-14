import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/codeaw_commands.dart';
import 'package:tako/core/den/codeaw_receipts.dart';
import 'package:tako/core/den/delegation_agent.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/core/permissions/permission_policy.dart';
import 'package:tako/core/providers/providers.dart';
import 'package:tako/data/audit_repository.dart';
import 'package:tako/data/database.dart';
import 'package:tako/ui/den/codeaw_delegation_screen.dart';

typedef _Json = Map<String, Object?>;
const device = 'ddddddddddddddddddddd', grant = 'ggggggggggggggggggggg';
final raw = List.filled(32, 19);
final secret = base64Url.encode(raw).replaceAll('=', '');
final provider = ProviderConfig(
  id: 'fixture',
  displayName: 'Fixture',
  apiType: ApiType.responses,
  baseUrl: 'https://model.test/v1',
  model: 'model-a',
  capabilities: const ProviderCapabilities(tools: true, builtInWebSearch: true),
);
int get now => DateTime.now().millisecondsSinceEpoch;

class _Adapter implements ProviderAdapter {
  final calls = <ChatRequest>[];
  String? choice;
  String arguments = '{}';
  bool duplicate = false;
  void Function()? onSend;
  @override
  Stream<ProviderEvent> send(
    ChatRequest request, {
    required CancelToken cancel,
  }) async* {
    calls.add(request);
    onSend?.call();
    if (choice == null) {
      yield const TextDelta('LEAF ANSWER');
    } else {
      yield ToolCallStart('model', choice!);
      yield ToolCallArgsDelta('model', arguments);
      yield const ToolCallEnd('model');
      if (duplicate) yield ToolCallStart('other', choice!);
    }
    yield Done(choice == null ? 'stop' : 'tool_calls');
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancel}) async => [];
}

/// Fake the relay here, not the client crypto, provider event loop, executor,
/// permission gate, audit database or encrypted write-ahead journal.
class _Relay {
  final deadline = now + 360000;
  final operations = <String>[];
  _Json? row;
  bool revoked = false, dropSubmit = false, dropClaim = false;
  final adapter = _Adapter();
  late final api = DenClient(
    Uri.parse('https://den.test'),
    token: 'login',
    client: MockClient(handle),
  );
  late final session = CodeawDelegations(api, device, grant, secret, deadline);
  List<int> aad(_Json item, [String? state]) => utf8.encode(
    jsonEncode([
      'connected:v1',
      device,
      grant,
      state == null ? 'delegate' : 'delegate-result',
      item['key'],
      item['parent'],
      item['root'],
      item['child'],
      item['direction'],
      1,
      item['expiresAt'],
      1,
      ?state,
    ]),
  );
  Future<String> seal(_Json item, _Json clear, [String? state]) async {
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode(clear)),
      secretKey: SecretKey(raw),
      aad: aad(item, state),
    );
    return base64.encode(box.concatenation());
  }

  Future<_Json> open({bool result = false}) async {
    final item = row!;
    final bytes = base64.decode(item[result ? 'result' : 'box'] as String);
    final clear = await AesGcm.with256bits().decrypt(
      SecretBox.fromConcatenation(bytes, nonceLength: 12, macLength: 16),
      secretKey: SecretKey(raw),
      aad: aad(item, result ? item['state'] as String : null),
    );
    return jsonDecode(utf8.decode(clear)) as _Json;
  }

  Future<void> incoming({String kind = 'text'}) async {
    final parent = CodeawTasks.newKey();
    final data = <String, Object?>{
      'key': CodeawTasks.newKey(),
      'parent': parent,
      'root': parent,
      'child': CodeawTasks.newKey(),
      'direction': 'toTako',
      'budget': 1,
      'depth': 1,
      'expiresAt': now + 110000,
      'state': 'pending',
      'revision': 1,
      'result': null,
    };
    data['box'] = await seal(data, {'kind': kind, 'text': 'PRIVATE TASK'});
    row = data;
  }

  Future<http.Response> handle(http.Request request) async {
    expect(request.headers['authorization'], 'Bearer login');
    expect(request.followRedirects, isFalse);
    expect(
      request.url.path,
      startsWith('/v1/codeaw/devices/$device/delegations'),
    );
    if (revoked) return http.Response('', 403);
    final identity = {'v': 1, 'grantId': grant};
    http.Response ok(_Json value) => http.Response(
      jsonEncode({...identity, ...value}),
      200,
      headers: {'content-type': 'application/json'},
    );
    if (request.method == 'GET') {
      return ok({
        'items': [?row],
      });
    }
    final op = request.url.pathSegments.last;
    operations.add(op);
    expect(request.body, isNot(contains('PRIVATE')));
    expect(request.body, isNot(contains('LEAF ANSWER')));
    final data = jsonDecode(request.body) as _Json;
    expect(data.remove('grantId'), grant);
    expect(data.remove('v'), 1);
    if (op == 'delegations') {
      row = {...data, 'revision': 1, 'state': 'pending', 'result': null};
      if (dropSubmit) throw const SocketException('ACK lost');
    } else {
      final item = row!;
      if (item['revision'] != data['revision']) return http.Response('', 409);
      expect(request.url.pathSegments[5], item['key']);
      item['revision'] = (item['revision'] as int) + 1;
      if (op == 'claim') {
        item['state'] = 'running';
        if (dropClaim) throw const SocketException('lost');
      } else if (op == 'finish') {
        item['state'] = data['state'];
        item['result'] = data['result'];
      } else if (op == 'cancel') {
        item['state'] = 'cancelled';
      } else {
        fail('Unknown action');
      }
    }
    return ok({'item': row});
  }
}

void main() {
  late _Relay relay;
  late Directory dir;
  late AppDatabase db;
  late CodeawReceipts journal;
  late bool live;
  late PermissionPolicy policy;
  final old = CodeawReceipts.directory;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('delegation_test');
    CodeawReceipts.directory = () async => dir;
    relay = _Relay();
    db = AppDatabase(NativeDatabase.memory());
    journal = await CodeawReceipts.open(relay.api, delegation: true);
    policy = const PermissionPolicy(
      fullPermissions: true,
      skipHighRiskConfirmations: true,
    );
    live = true;
  });
  tearDown(() async {
    CodeawReceipts.directory = old;
    await db.close();
    relay.api.close();
    await dir.delete(recursive: true);
  });
  DelegationAgent agent([CodeawDelegations? api, bool Function()? active]) =>
      DelegationAgent(
        api: api ?? relay.session,
        provider: provider,
        adapterFor: (_) async => relay.adapter,
        audit: AuditRepository(db),
        policy: () => policy,
        live: active ?? () => live,
      );
  Future<String> ask(
    DelegationAgent turn, {
    bool allow = true,
    Delegation? selected,
  }) => turn.ask(
    question: 'PRIVATE TASK',
    journal: journal,
    authorize: (_) async => allow,
    selected: selected,
  );
  test(
    'one explicit turn: model chooses delegation, not authority, text or budget',
    () async {
      relay.adapter.choice = 'delegate_to_codeaw';
      final turn = agent();
      expect(await ask(turn), startsWith('已向電腦'));
      final call = relay.adapter.calls.single;
      expect(call.maxTokens, 512);
      expect(call.messages.single.text, 'PRIVATE TASK');
      expect(call.messages.single.conversationId, relay.row!['parent']);
      expect(call.tools.map((t) => t.name), [
        'discover_codeaw',
        'delegate_to_codeaw',
      ]);
      expect(call.builtInWebSearch, isFalse);
      expect(relay.row!['root'], relay.row!['parent']);
      expect(relay.row!['budget'], 1);
      expect(relay.row!['depth'], 1);
      expect(relay.row!['expiresAt'], lessThanOrEqualTo(now + 115000));
      expect(await relay.open(), {'kind': 'text', 'text': 'PRIVATE TASK'});
      expect(await journal.pending(device), isNull);
      await expectLater(ask(turn), throwsStateError);
      expect(relay.operations, ['delegations']);
      final audit = await db.select(db.auditRecords).get();
      expect(audit.single.arguments, '{}');
      expect(audit.toString(), isNot(contains('PRIVATE TASK')));
    },
  );
  test(
    'full permissions cannot bypass opt-in; policy denial and foreground loss fail closed',
    () async {
      relay.adapter.choice = 'delegate_to_codeaw';
      expect(await ask(agent(), allow: false), contains('未授權'));
      policy = const PermissionPolicy(
        overrides: {'delegate_to_codeaw': ToolPermission.deny},
      );
      await expectLater(ask(agent()), throwsFormatException);
      live = false;
      await expectLater(ask(agent()), throwsA(isA<RequestCancelled>()));
      expect(relay.operations, isEmpty);
    },
  );
  test(
    'no credential injection, multiple calls, arbitrary tool or extra fields',
    () async {
      relay.adapter.choice = 'delegate_to_codeaw';
      relay.adapter.arguments = '{"parent":"other","budget":123}';
      await expectLater(ask(agent()), throwsFormatException);
      relay.adapter.arguments = '{}';
      relay.adapter.duplicate = true;
      await expectLater(ask(agent()), throwsFormatException);
      relay.adapter.duplicate = false;
      relay.adapter.choice = 'run_shell';
      await expectLater(ask(agent()), throwsFormatException);
      expect(relay.operations, isEmpty);
    },
  );
  test(
    'post committed but receipt lost: fresh journal reconciles aliases without repeating POST',
    () async {
      relay.adapter.choice = 'delegate_to_codeaw';
      relay.dropSubmit = true;
      await expectLater(ask(agent()), throwsFormatException);
      final other = await CodeawReceipts.open(relay.api);
      expect(await other.pending(device), isNull);
      final next = await CodeawReceipts.open(relay.api, delegation: true);
      final pending = await next.pending(device);
      expect(pending!.child, relay.row!['child']);
      final bytes =
          (await dir.list().where((entity) => entity is File).first as File)
              .readAsBytesSync();
      final text = utf8.decode(bytes, allowMalformed: true);
      expect(text, isNot(contains('PRIVATE')));
      expect(text, isNot(contains(pending.key)));
      expect(
        (await next.inspectDelegations(relay.session, []))!.key,
        pending.key,
      );
      expect(
        await next.inspectDelegations(
          relay.session,
          await relay.session.list(),
        ),
        isNull,
      );
      expect(relay.operations, ['delegations']);
    },
  );
  test(
    'authenticated selected status, result and cancel are not new child jobs',
    () async {
      relay.adapter.choice = 'delegate_to_codeaw';
      await ask(agent());
      final task = (await relay.session.list()).single;
      relay.adapter.choice = 'observe_codeaw';
      expect(await ask(agent(), selected: task), contains('pending'));
      relay.adapter.choice = 'cancel_codeaw';
      expect(await ask(agent(), selected: task, allow: false), contains('未授權'));
      expect(await ask(agent(), selected: task), contains('取消'));
      expect(relay.operations, ['delegations', 'cancel']);
      final item = relay.row!;
      item['state'] = 'completed';
      item['revision'] = 3;
      item['result'] = await relay.seal(item, {
        'text': 'PRIVATE RETURN',
      }, 'completed');
      relay.adapter.choice = 'retrieve_codeaw_result';
      expect(
        await ask(agent(), selected: (await relay.session.list()).single),
        'PRIVATE RETURN',
      );
      expect(
        relay.adapter.calls.last.messages.single.text,
        isNot(contains('PRIVATE RETURN')),
      );
      expect(
        (await db.select(db.auditRecords).get()).toString(),
        isNot(contains('PRIVATE RETURN')),
      );
    },
  );
  test(
    'incoming model dispatch requires a live unique claim, zero tools / no recursion',
    () async {
      await relay.incoming();
      final item = (await relay.session.list()).single;
      await agent().answer(item);
      expect(relay.operations, ['claim', 'finish']);
      final call = relay.adapter.calls.single;
      expect(call.tools, isEmpty);
      expect(call.maxTokens, 512);
      expect(call.builtInWebSearch, isFalse);
      expect(call.messages.single.conversationId, item.child);
      expect(await relay.open(result: true), {'text': 'LEAF ANSWER'});
      await expectLater(agent().answer(item), throwsA(isA<DenException>()));
      expect(relay.adapter.calls, hasLength(1));
      await relay.incoming();
      relay.adapter.choice = 'delegate_to_codeaw';
      await expectLater(
        agent().answer((await relay.session.list()).single),
        throwsFormatException,
      );
      expect(relay.row!['state'], 'unknown');
      expect(relay.operations, isNot(contains('delegations')));
    },
  );
  test(
    'lost claim is never execution; revoked, stale or modified receipt rejected',
    () async {
      await relay.incoming();
      final task = (await relay.session.list()).single;
      relay.dropClaim = true;
      await expectLater(agent().answer(task), throwsA(isA<SocketException>()));
      expect(relay.adapter.calls, isEmpty);
      await expectLater(
        agent().answer((await relay.session.list()).single),
        throwsFormatException,
      );
      relay.row!['child'] = CodeawTasks.newKey();
      await expectLater(relay.session.list(), throwsA(anything));
      relay.revoked = true;
      await expectLater(relay.session.list(), throwsA(isA<DenException>()));
    },
  );
  test('revoke after model dispatch never sends a result', () async {
    await relay.incoming();
    relay.adapter.onSend = () {
      relay.revoked = true;
    };
    await expectLater(
      agent().answer((await relay.session.list()).single),
      throwsA(isA<DenException>()),
    );
    expect(relay.operations, ['claim']);
    expect(relay.adapter.calls, hasLength(1));
  });
  test('active cancellation does not pretend the provider stopped', () async {
    await relay.incoming();
    relay.adapter.onSend = () {
      relay.row!['revision'] = 3;
      relay.row!['state'] = 'cancelling';
    };
    await expectLater(
      agent().answer((await relay.session.list()).single),
      throwsA(isA<RequestCancelled>()),
    );
    expect(relay.operations, ['claim', 'finish']);
    expect(relay.row!['state'], 'unknown');
    expect(await relay.open(result: true), {'text': ''});
  });
  test(
    'human intervention stays on the human path and uses its own one-shot reply',
    () async {
      await relay.incoming(kind: 'question');
      final item = (await relay.session.list()).single;
      await expectLater(agent().answer(item), throwsFormatException);
      final current = await relay.session.claim(item, () => true);
      await relay.session.finish(
        current,
        'completed',
        () => true,
        answer: 'MY RESPONSE',
      );
      expect(await relay.open(result: true), {'text': 'MY RESPONSE'});
      expect(relay.adapter.calls, isEmpty);
    },
  );
  test(
    'local answer, discovery and repeated receipt revisions do not mint child jobs',
    () async {
      expect(await ask(agent()), 'LEAF ANSWER');
      relay.adapter.choice = 'discover_codeaw';
      expect(await ask(agent()), contains('Codeaw'));
      expect(relay.operations, isEmpty);
      await relay.incoming();
      relay.row!['state'] = 'completed';
      relay.row!['revision'] = 3;
      await expectLater(relay.session.list(), throwsFormatException);
    },
  );
  testWidgets(
    'foreground request displays exact destination; no dispatch until explicit acceptance',
    (tester) async {
      await tester.runAsync(relay.incoming);
      final pc = CodeawDevice.fromJson({
        'deviceId': device,
        'name': 'Test PC',
        'type': 'codeaw',
        'expiresAt': relay.deadline,
        'scopes': ['presence:publish'],
        'agents': [],
        'runs': [],
      });
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 18)),
          );
          await tester.pump(const Duration(milliseconds: 35));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          home: CodeawDelegationScreen(
            api: relay.api,
            device: pc,
            grantId: grant,
            expiresAt: relay.deadline,
            provider: agent().destination,
            canAsk: true,
            available: () => live,
            agent: agent,
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), secret);
      await tester.tap(find.text('解鎖與對帳'));
      await settle();
      expect(find.text('PRIVATE TASK'), findsOneWidget);
      expect(find.textContaining('https://model.test · model-a'), findsWidgets);
      expect(relay.operations, isEmpty);
      expect(relay.adapter.calls, isEmpty);
      final accept = find.text('同意這次模型回覆');
      await tester.ensureVisible(accept);
      await tester.pump();
      await tester.tap(accept);
      await settle();
      expect(relay.operations, ['claim', 'finish']);
      expect(relay.adapter.calls, hasLength(1));
      expect(find.textContaining('LEAF ANSWER'), findsOneWidget);
      relay.revoked = true;
      await tester.pump(const Duration(seconds: 5));
      await settle();
      expect(find.text('PRIVATE TASK'), findsNothing);
      expect(find.textContaining('授權已失效'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
