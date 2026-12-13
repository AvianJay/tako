// Test-only reader used by the Codeaw bridge's den-smoke.mjs --viewer.
// Accept only a loopback fixture and a synthetic token supplied over stdin.
// No Flutter engine, account storage, device setup or persistent connection.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/den_client.dart';

Future<void> main() async {
  final data =
      jsonDecode(await stdin.transform(utf8.decoder).join())
          as Map<String, Object?>;
  final port = data['port'] as int;
  if (port <= 0 || port > 65535) throw ArgumentError('Invalid local port');
  final viewer = DenClient(
    Uri(scheme: 'http', host: '127.0.0.1', port: port),
    token: data['viewer'] as String,
  );
  final cancel = Completer<void>();
  try {
    final info = await viewer.info();
    if (!info.features.contains('codeaw-readonly-v1')) {
      throw StateError('Missing feature');
    }
    await viewer
        .codeawNotices(cancel.future)
        .first
        .timeout(const Duration(seconds: 30));
    cancel.complete();
    final device = (await viewer.codeawDevices()).single;
    final summary = device.runs.single;
    final reference = CodeawRef.parse(summary.ref.link);
    if (reference == null ||
        reference != summary.ref ||
        !device.shareRuns ||
        summary.state != 'completed' ||
        summary.attempt != null) {
      throw StateError('Unexpected summary');
    }
    final detail = await viewer.codeawDetail(reference);
    if (detail.ref != reference ||
        detail.revision != summary.revision ||
        detail.state != summary.state ||
        detail.attempt != 1 ||
        detail.createdAt == null ||
        detail.updatedAt == null) {
      throw StateError('Unexpected detail');
    }
    stdout.writeln('PASS');
  } finally {
    if (!cancel.isCompleted) cancel.complete();
    viewer.close();
  }
}
