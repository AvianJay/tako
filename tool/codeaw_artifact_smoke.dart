// Connected artifact smoke client. Only the caller's disposable loopback Den.
import 'dart:convert';
import 'dart:io';

import 'package:tako/core/den/den_client.dart';

Future<void> main() async {
  final config =
      jsonDecode(await stdin.transform(utf8.decoder).join())
          as Map<String, Object?>;
  final port = config['port'] as int;
  if (port <= 0 || port > 65535) throw ArgumentError('Expected a test port');
  final viewer = DenClient(
    Uri(scheme: 'http', host: '127.0.0.1', port: port),
    token: config['token'] as String,
  );
  try {
    final info = await viewer.info();
    if (!info.features.contains('codeaw-artifacts-v1')) {
      throw StateError('Missing scoped feature');
    }
    final device = (await viewer.codeawDevices()).single;
    final artifact = (await viewer.codeawArtifacts(device.id)).single;
    if (artifact.run != device.runs.single.ref ||
        artifact.name != 'report.md' ||
        artifact.id != config['artifactId']) {
      throw StateError('Unexpected artifact identity');
    }
    final bytes = await viewer.downloadCodeawArtifact(artifact);
    if (utf8.decode(bytes) != 'Connected fixture report') {
      throw StateError('Unexpected contents');
    }
    stdout.writeln('PASS');
  } finally {
    viewer.close();
  }
}
