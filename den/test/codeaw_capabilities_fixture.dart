// Loopback fixture for Codeaw's den-capabilities-smoke.mjs. All upstream
// requests use the existing in-process fake clients; no production secrets.
import 'dart:convert';
import 'dart:io';
import 'package:shelf/shelf_io.dart' as io;
import 'package:tako_den/tako_den.dart';

import 'fake_mcp.dart';
import 'support.dart';

Future<void> main() async {
  final first = await stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .first;
  final config = jsonDecode(first) as Map;
  final mcp = FakeMcpServer(requireToken: 'mock-secret');
  final h = Harness(
    config: const DenConfig(
      codeawReadOnly: true,
      codeawMobile: true,
      codeawConnectors: true,
      codeawGateway: true,
      upstreams: [
        Upstream(
          name: 'fixture',
          baseUrl: 'https://models.invalid/v1',
          apiKey: 'upstream-key',
          models: ['mock'],
        ),
      ],
    ),
    mcp: mcp.client(),
  );
  final account = h.store.createUser(
    'fixture',
    config['password'] as String,
    isAdmin: true,
  );
  await h.server.connectors.save({
    'name': 'notes',
    'url': mcp.url.toString(),
    'auth': 'bearer',
    'token': 'mock-secret',
  }, ownerId: account.id);
  final server = await io.serve(
    h.server.handler,
    InternetAddress.loopbackIPv4,
    config['port'] as int,
  );
  stdout.writeln('READY');
  await ProcessSignal.sigterm.watch().first;
  await server.close(force: true);
  await h.close();
}
