import 'dart:async';
import 'dart:convert';

/// Per-user (or explicitly scoped device) broadcast of wake-up notices.
/// A notice is not a durable record: reconnecting clients pull a snapshot.
final class EventHub {
  final _streams = <String, StreamController<String>>{};
  final _checks = <void Function()>{};

  /// Revoke open streams promptly when a device is deleted. Also re-check on
  /// each delivery and keepalive for changes made by other server components.
  void recheck() {
    for (final check in _checks.toList()) {
      check();
    }
  }

  Stream<List<int>> subscribe(String userId, {bool Function()? authorized}) {
    final controller = _streams.putIfAbsent(
      userId,
      StreamController<String>.broadcast,
    );
    late final StreamController<List<int>> out;
    StreamSubscription<String>? events;
    Timer? keepAlive;
    void check() {
      if (!out.isClosed && authorized != null && !authorized()) {
        keepAlive?.cancel();
        out.close();
      }
    }

    void send(String data) {
      check();
      if (!out.isClosed) out.add(utf8.encode(data));
    }

    out = StreamController<List<int>>(
      onListen: () {
        if (authorized != null) _checks.add(check);
        send(': connected\n\n');
        if (out.isClosed) return;
        events = controller.stream.listen(
          send,
          onDone: () {
            keepAlive?.cancel();
            out.close();
          },
        );
        keepAlive = Timer.periodic(
          const Duration(seconds: 25),
          (_) => send(': ping\n\n'),
        );
      },
      onCancel: () async {
        _checks.remove(check);
        keepAlive?.cancel();
        await events?.cancel();
        if (!controller.hasListener &&
            identical(_streams[userId], controller)) {
          _streams.remove(userId);
          await controller.close();
        }
      },
    );
    return out.stream;
  }

  void publish(String userId, String event, Object data) {
    _streams[userId]?.add('event: $event\ndata: ${jsonEncode(data)}\n\n');
  }

  Future<void> close() async {
    for (final controller in _streams.values.toList()) {
      await controller.close();
    }
    _streams.clear();
  }
}
