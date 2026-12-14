// Companion to the isolated Codeaw registry smoke. Simulates user actions,
// not physical device permissions. No credential, key or prompt is logged.
import 'dart:convert';
import 'dart:io';
import 'package:tako/core/den/den_client.dart';

Future<void> main() async {
  DenClient? client;
  late CodeawReview mobile, connector;
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      final data = jsonDecode(line) as Map;
      switch (data['action']) {
        case 'open':
          client = DenClient(
            Uri(scheme: 'http', host: '127.0.0.1', port: data['port'] as int),
            token: data['viewer'] as String,
          );
          final pc = (await client.codeawDevices()).single;
          mobile = CodeawReview(
            client,
            pc.id,
            data['mobile'] as String,
            mobileKey: data['key'] as String,
          );
          connector = CodeawReview(client, pc.id, data['connector'] as String);
          await mobile.advertise(
            ['question', 'attachment', 'notify', 'shortcut'],
            ['Fixture'],
            data['expiry'] as int,
          );
        case 'connector':
          final request = (await connector.list()).single;
          if (request.data['name'] != 'notes' ||
              request.data['tool'] != 'echo' ||
              (request.data['arguments'] as Map)['text'] != 'mock query') {
            throw StateError('Incorrect call');
          }
          if (await request.decide(true) != 'returned') {
            throw StateError('Not answered');
          }
        case 'mobile':
          final request = (await mobile.list()).single;
          if (request.kind != 'question' || request.prompt != 'PRIVATE ASK') {
            throw StateError('Unexpected request');
          }
          await request.decide(true);
          await request.complete({'answer': 'PRIVATE REPLY'});
        case 'decline':
          await (await mobile.list()).single.decide(false);
        default:
          throw StateError('Unknown fixture action');
      }
      stdout.writeln('PASS');
    }
  } finally {
    client?.close();
  }
}
