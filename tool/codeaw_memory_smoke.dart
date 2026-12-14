// Invoked only by Codeaw's disposable loopback smoke. No account sync.
import 'dart:convert';
import 'dart:io';

import 'package:tako/core/den/den_client.dart';

void check(bool ok) {
  if (!ok) throw StateError('Unexpected memory state');
}

Future<void> main() async {
  final config =
      jsonDecode(await stdin.transform(utf8.decoder).join())
          as Map<String, Object?>;
  final port = config['port'] as int;
  if (port <= 0 || port > 65535) throw ArgumentError('Test port required');
  final api = DenClient(
    Uri(scheme: 'http', host: '127.0.0.1', port: port),
    token: config['token'] as String,
  );
  final grant = config['grantId'] as String;
  final id = config['id'] as String;
  try {
    final pc = (await api.codeawDevices()).single;
    check(
      (await api.info()).features.contains('codeaw-memory-v1') && !pc.shareRuns,
    );
    Future<Map<String, Object?>> call(
      String method, [
      Map<String, Object?> data = const {},
    ]) => api.sharedMemory(pc.id, grant, method, {'grantId': grant, ...data});
    final rows = ((await call('list'))['records'] as List)
        .cast<Map<String, Object?>>();
    final item = rows.singleWhere((r) => r['id'] == id);
    final common = {'v': 1, 'id': id, 'expected': 1};
    if (config['stage'] == 'edit') {
      check(
        rows.length == 1 &&
            item['value'] == 'Fixture' &&
            item['linked'] == false,
      );
      await call('change', {...common, 'action': 'accept'});
      await call('change', {
        ...common,
        'action': 'put',
        'kind': 'memory',
        'value': 'Edited',
        'operation': '1ab17965-ee33-4ef0-8530-78a9d8118de4',
      });
      await call('change', {
        ...common,
        'action': 'put',
        'expected': 0,
        'kind': 'identity',
        'value': 'Sky',
        'id': 'b678c3a0-ab2c-417e-a2a5-6494b38038e5',
        'operation': '2ab17965-ee33-4ef0-8530-78a9d8118de4',
      });
    } else {
      check(rows.length == 2 && item['value'] == null && item['revision'] == 3);
      check(rows.singleWhere((r) => r['kind'] == 'identity')['linked'] == true);
      check(
        ((await call('history', {'id': id}))['history'] as List).length == 3,
      );
      await api.revokeCodeawService(pc.id, grant);
    }
    stdout.writeln('PASS');
  } finally {
    api.close();
  }
}
