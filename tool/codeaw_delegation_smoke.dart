// Disposable loopback fixture. Real viewer transport and cryptography;
// test-controlled local consent and answers, never a real model or phone.
import 'dart:convert';
import 'dart:io';

import 'package:tako/core/den/codeaw_commands.dart';
import 'package:tako/core/den/den_client.dart';

Future<void> main() async {
  CodeawDelegations? client;
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      final data = jsonDecode(line) as Map<String, Object?>;
      final session = client;
      if (session == null) {
        final port = data['port'] as int;
        if (port <= 0 || port > 65535) throw ArgumentError('Invalid port');
        final api = DenClient(
          Uri(scheme: 'http', host: '127.0.0.1', port: port),
          token: data['viewer'] as String,
        );
        final device = data['deviceId'] as String,
            grant = data['grantId'] as String;
        final scopes = ((await api.codeawServices(device))['services'] as List)
            .cast<Map<String, Object?>>();
        final match = scopes.singleWhere(
          (r) => r['scope'] == 'agents:delegate' && r['grantId'] == grant,
        );
        client = CodeawDelegations(
          api,
          device,
          grant,
          data['key'] as String,
          match['expiresAt'] as int,
        );
        await client.list();
        stdout.writeln(jsonEncode({'ready': true}));
      } else if (data['send'] case final String question) {
        final item = await session.submit(
          key: CodeawTasks.newKey(),
          parent: CodeawTasks.newKey(),
          child: CodeawTasks.newKey(),
          expiresAt: DateTime.now().millisecondsSinceEpoch + 100000,
          text: question,
          live: () => true,
        );
        stdout.writeln(jsonEncode({'key': item.key}));
      } else {
        final items = await session.list();
        if (data['answer'] case final String key) {
          final item = await session.claim(
            items.singleWhere((i) => i.key == key),
            () => true,
          );
          final done = await session.finish(
            item,
            'completed',
            () => true,
            answer: data['text'] as String,
          );
          stdout.writeln(jsonEncode({'state': done.state}));
        } else if (data['cancel'] case final String key) {
          final item = await session.cancel(
            items.singleWhere((i) => i.key == key),
            () => true,
          );
          stdout.writeln(jsonEncode({'state': item.state}));
        } else {
          stdout.writeln(
            jsonEncode({
              'items': [
                for (final i in items)
                  {
                    'key': i.key,
                    'direction': i.direction,
                    'state': i.state,
                    'text': i.answer,
                  },
              ],
            }),
          );
        }
      }
      await stdout.flush();
    }
  } finally {
    client?.api.close();
  }
}
