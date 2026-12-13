import 'dart:io';

import 'package:tako_den/src/api.dart' show ApiException, now;
import 'package:tako_den/src/codeaw_delivery.dart';
import 'package:tako_den/src/secrets.dart' show digest;
import 'package:tako_den/tako_den.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Store store;
  late String viewer;
  late String target;
  late int deadline;
  late int clock;
  late bool authorized;
  late CodeawDelivery queue;
  const alias = '2f317335-be90-4169-9dfb-e0f7cb7c4c26';
  DeliveryIntent request({
    String key = 'request-abcdefghijk',
    String resource = 'personal',
    IntentKind kind = IntentKind.create,
    int? expiresAt,
    String? actor,
  }) => (
    viewer: actor ?? viewer,
    target: target,
    key: key,
    resource: resource,
    kind: kind,
    expectedRevision: kind == IntentKind.create ? 0 : 1,
    payloadDigest: digest('PRIVATE'),
    expiresAt: expiresAt ?? deadline,
  );
  void reopen() {
    store = Store.open('${dir.path}/queue.sqlite');
    queue = CodeawDelivery(
      store,
      permit: (intent) => authorized,
      clock: () => clock,
    );
  }

  Matcher status(int code) =>
      throwsA(isA<ApiException>().having((e) => e.status, 'status', code));
  setUp(() {
    dir = Directory.systemTemp.createTempSync('delivery-');
    authorized = true;
    clock = now();
    reopen();
    final owner = store.createUser('fixture', null);
    viewer = store.createDevice(owner, 'Tako').$1.id;
    target = newId();
    deadline = clock + 60000;
    store.db.execute(
      'INSERT INTO codeaw_devices(id,viewer_id,token_hash,name,share_runs,expires_at) VALUES(?,?,?,?,?,?)',
      [target, viewer, digest('unused'), 'Bridge', 1, deadline + 60000],
    );
  });
  tearDown(() {
    store.close();
    dir.deleteSync(recursive: true);
  });

  test(
    'a viewer grant alone never enables delivery; resource and actor are bound',
    () {
      expect(() => CodeawDelivery(store).enqueue(request()), status(403));
      expect(
        () => queue.enqueue(request(actor: 'some-other-device')),
        status(403),
      );
      expect(() => queue.enqueue(request(resource: 'shell')), status(400));
      expect(
        () => queue.enqueue(
          request(
            kind: IntentKind.approve,
            resource: alias,
            expiresAt: clock + 180000,
          ),
        ),
        status(400),
      );
      expect(() => queue.enqueue(request(expiresAt: clock - 1)), status(400));
      expect(store.db.select('SELECT * FROM codeaw_delivery'), isEmpty);
    },
  );

  test(
    'durable idempotent retry after restart and single binding of owner assigned run alias',
    () {
      final intent = request();
      final pending = queue.enqueue(intent);
      expect(pending.state, DeliveryState.pending);
      expect(queue.enqueue(intent), pending);
      expect(() => queue.enqueue(request(resource: 'codex')), status(409));
      store.close();
      reopen();
      final delivered = queue.receive(intent);
      expect(delivered.state, DeliveryState.delivered);
      expect(delivered.id, pending.id);
      expect(queue.receive(intent), delivered);
      final ack = queue.acknowledge(
        intent,
        revision: delivered.revision,
        ownerRunAlias: alias,
      );
      expect(ack.state, DeliveryState.accepted);
      expect(
        queue.acknowledge(
          intent,
          revision: delivered.revision,
          ownerRunAlias: alias,
        ),
        ack,
      );
      expect(
        () => queue.acknowledge(
          intent,
          revision: delivered.revision,
          ownerRunAlias: 'different-run-alias',
        ),
        status(409),
      );
      expect(() => queue.receive(intent), status(409));
      expect(queue.enqueue(intent), ack);
      final rows = store.db.select('SELECT * FROM codeaw_delivery');
      expect(rows, hasLength(1));
      expect(rows.single.values.join(), isNot(contains('PRIVATE')));
    },
  );

  test(
    'withdraw before delivery, recheck grants at delivery and ack, cascade revocation',
    () {
      final cancel = request();
      queue.enqueue(cancel);
      expect(queue.withdraw(cancel).state, DeliveryState.withdrawn);
      expect(() => queue.receive(cancel), status(409));
      final pending = request(key: 'new-pending-delivery');
      queue.enqueue(pending);
      final delivered = request(
        key: 'second-control-delivery',
        resource: alias,
        kind: IntentKind.cancel,
      );
      queue.enqueue(delivered);
      final lease = queue.receive(delivered);
      authorized = false;
      expect(() => queue.receive(pending), status(409));
      expect(
        () => queue.acknowledge(
          delivered,
          revision: lease.revision,
          ownerRunAlias: alias,
        ),
        status(409),
      );
      expect(queue.status(delivered).state, DeliveryState.revoked);
      store.db.execute('DELETE FROM codeaw_devices WHERE id=?', [target]);
      expect(store.db.select('SELECT * FROM codeaw_delivery'), isEmpty);
      expect(() => queue.receive(delivered), status(404));
    },
  );

  test('an expired sensitive request cannot be accepted after reconnect', () {
    final approval = request(
      kind: IntentKind.approve,
      resource: alias,
      expiresAt: clock + 300,
    );
    queue.enqueue(approval);
    final claimed = queue.receive(approval);
    clock += 350;
    expect(queue.status(approval).state, DeliveryState.expired);
    expect(
      () => queue.acknowledge(
        approval,
        revision: claimed.revision,
        ownerRunAlias: alias,
      ),
      status(409),
    );
  });
}
