// Real Tako transport for the Codeaw loopback-only commands smoke test.
// Only synthetic keys are accepted via stdin; none are printed or persisted.
import 'dart:convert';
import 'dart:io';

import 'package:tako/core/den/codeaw_commands.dart';
import 'package:tako/core/den/den_client.dart';

typedef _Map = Map<String, Object?>;

Future<void> main() async {
  DenClient? viewer;
  late CodeawTasks tasks;
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      final data = jsonDecode(line) as _Map;
      if (viewer == null) {
        final port = data['port'] as int;
        if (port <= 0 || port > 65535) throw ArgumentError('Invalid port');
        viewer = DenClient(
          Uri(scheme: 'http', host: '127.0.0.1', port: port),
          token: data['viewer'] as String,
        );
        final device = (await viewer.codeawDevices()).single;
        tasks = CodeawTasks(
          viewer,
          device.id,
          data['grantId'] as String,
          data['key'] as String,
        );
      }
      final kind = data['kind'];
      String? submitted;
      if (kind == 'withdraw') {
        await tasks.withdraw(data['key'] as String);
      } else if (kind != null) {
        final envelope = await tasks.prepare(
          key: CodeawTasks.newKey(),
          kind: kind as String,
          resource: (data['resource'] as String?) ?? 'personal',
          expectedRevision: (data['revision'] as int?) ?? 0,
          expiresAt:
              (data['expiresAt'] as int?) ??
              DateTime.now().millisecondsSinceEpoch + 60000,
          content: data['content'] as _Map,
        );
        await tasks.submit(envelope);
        if (data['duplicate'] == true) await tasks.submit(envelope);
        submitted = envelope['key'] as String;
      }
      final page = await tasks.list();
      stdout.writeln(
        jsonEncode({
          'personal': page.personal,
          'items': page.items,
          'submitted': submitted,
        }),
      );
    }
  } finally {
    viewer?.close();
  }
}
