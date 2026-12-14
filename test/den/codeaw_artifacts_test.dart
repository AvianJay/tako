import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/den/codeaw.dart';
import 'package:tako/core/den/den_client.dart';
import 'package:tako/ui/den/codeaw_artifacts_screen.dart';

const pc = 'abcdefghij1234567890a';
const grant = '9876543210qwertyuiopa';
const id = '0f317335-be90-4169-9dfb-e0f7cb7c4c26';
const run = 'df317335-be90-4169-9dfb-e0f7cb7c4c26';
final bytes = utf8.encode('Report with [text](https://example.org)');
final digest = sha256.convert(bytes).toString();
const base = '/v1/codeaw/devices/$pc/artifacts';
Map<String, Object?> metadata() => {
  'v': 1,
  'runId': run,
  'artifactId': id,
  'name': 'report.md',
  'size': bytes.length,
  'sha256': digest,
  'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
};
final device = CodeawDevice.fromJson({
  'deviceId': pc,
  'type': 'codeaw',
  'name': 'Studio',
  'online': true,
  'scopes': ['presence:publish', 'runs:publish'],
  'agents': ['personal'],
  'expiresAt': DateTime.now().millisecondsSinceEpoch + 3600000,
  'runs': [
    {'id': run, 'kind': 'interactive', 'state': 'completed', 'revision': 3},
  ],
});

// As in den_widget_test.dart, let streamed HTTP futures finish across clock zones.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late int transfers;
  late DenClient client;
  late List<int> reply;
  late Map<String, Object?> info;
  late bool revoked;

  void initialize() {
    transfers = 0;
    revoked = false;
    reply = bytes;
    info = metadata();
    client = DenClient(
      Uri.parse('https://den.local'),
      token: 'viewer',
      client: MockClient((request) async {
        expect(request.followRedirects, isFalse);
        expect(request.headers['authorization'], 'Bearer viewer');
        if (request.method == 'GET' && request.url.path == base) {
          return http.Response(
            jsonEncode({
              'v': 1,
              'deviceId': pc,
              'grantId': grant,
              'artifacts': [if (!revoked) info],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        expect(request.method, 'POST');
        expect(request.url.path, '$base/$id/download');
        expect(jsonDecode(request.body), {
          'v': 1,
          'runId': run,
          'sha256': digest,
          'grantId': grant,
        });
        ++transfers;
        return http.Response.bytes(
          reply,
          200,
          headers: {'content-type': 'application/octet-stream'},
        );
      }),
    );
  }

  tearDown(() => client.close());

  test(
    'list never fetches bytes; download validates size, hash and alias',
    () async {
      initialize();
      final item = (await client.codeawArtifacts(pc)).single;
      expect(item.run, device.runs.single.ref);
      expect(transfers, 0);
      expect(await client.downloadCodeawArtifact(item), bytes);
      reply = [...bytes]..[0] = 0;
      await expectLater(
        client.downloadCodeawArtifact(item),
        throwsFormatException,
      );
      reply = [...bytes, 0];
      await expectLater(
        client.downloadCodeawArtifact(item),
        throwsA(isA<DenException>()),
      );
    },
  );

  test(
    'strict names, sizes, alias, expiry, format and no arbitrary file fields',
    () async {
      initialize();
      for (final update in [
        {'name': '../fake.md'},
        {'name': 'C:\\secret.md'},
        {'name': 'bad.exe'},
        {'name': 'a\u202eevil.md'},
        {'size': 8388609},
        {'size': -1},
        {'artifactId': '../../../demo'},
        {'v': 1.0},
        {'url': 'https://third.party/'},
      ]) {
        info = {...metadata(), ...update};
        await expectLater(client.codeawArtifacts(pc), throwsFormatException);
      }
      info = {...metadata(), 'expiresAt': 1};
      expect(await client.codeawArtifacts(pc), isEmpty);
      expect(transfers, 0);
    },
  );

  testWidgets(
    'select, preview literal text, confirm destination, reject stale export',
    (tester) async {
      initialize();
      Uint8List? saved;
      await tester.pumpWidget(
        MaterialApp(
          home: CodeawArtifactsScreen(
            api: client,
            device: device,
            save: (name, data) async {
              expect(name, 'report.md');
              saved = data;
              return true;
            },
          ),
        ),
      );
      await _settle(tester);
      expect(find.text('report.md'), findsOneWidget);
      expect(find.text('儲存到裝置'), findsNothing);
      expect(transfers, 0);
      await tester.tap(find.text('report.md'));
      await _settle(tester);
      expect(find.text(utf8.decode(bytes)), findsOneWidget);
      expect(transfers, 1);
      expect(saved, isNull);
      await tester.ensureVisible(find.text('儲存到裝置'));
      await tester.tap(find.text('儲存到裝置'));
      await _settle(tester);
      expect(saved, bytes);
      saved = null;
      revoked = true;
      await tester.tap(find.text('儲存到裝置'));
      await _settle(tester);
      expect(saved, isNull);
      expect(find.text('儲存到裝置'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('digest mismatch offers no preview or download', (tester) async {
    initialize();
    reply = [...bytes]..[1] = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: CodeawArtifactsScreen(api: client, device: device),
      ),
    );
    await _settle(tester);
    await tester.tap(find.text('report.md'));
    await _settle(tester);
    expect(find.textContaining('未通過驗證'), findsOneWidget);
    expect(find.text('儲存到裝置'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
