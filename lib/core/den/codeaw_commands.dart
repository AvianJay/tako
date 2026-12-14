import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import '../util/json.dart';
import 'codeaw.dart';
import 'den_client.dart';

typedef CodeawCommandPage = ({
  bool personal,
  List<JsonMap> items,
  int? observedAt,
});

/// Per-grant, manually transferred device secret. Den never sees it. No link
/// to model credentials, the user's ordinary sync records or chat history.
final class CodeawTasks {
  CodeawTasks(this.api, String device, String grant, String key)
    : deviceId = codeawDeviceId(device),
      grantId = codeawDeviceId(grant),
      _key = SecretKey(_decode(key)) {
    if (api.server.scheme != 'https' &&
        !(api.server.scheme == 'http' &&
            const {'127.0.0.1', '::1'}.contains(api.server.host))) {
      throw const FormatException('Secure Den required');
    }
  }

  final DenClient api;
  final String deviceId;
  final String grantId;
  final SecretKey _key;
  final _cipher = AesGcm.with256bits();
  static List<int> _decode(String value) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(value)) {
      throw const FormatException('Invalid key');
    }
    final bytes = base64Url.decode(base64Url.normalize(value));
    if (base64Url.encode(bytes).replaceAll('=', '') != value) {
      throw const FormatException('Invalid key');
    }
    return bytes;
  }

  static bool validDelivery(JsonMap row) => switch (row['delivery']) {
    'pending' => row['deliveryRevision'] == 1,
    'delivered' || 'withdrawn' => row['deliveryRevision'] == 2,
    'accepted' || 'rejected' => row['deliveryRevision'] == 3,
    'expired' || 'revoked' => const {2, 3}.contains(row['deliveryRevision']),
    _ => false,
  };

  static String newKey() {
    final bytes = List.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((n) => n.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static final _random = Random.secure();

  List<int> _aad(List<Object> fields) =>
      utf8.encode(jsonEncode(['connected:v1', deviceId, grantId, ...fields]));

  Future<JsonMap> _open(Object? encoded, List<Object> fields) async {
    if (encoded is! String || encoded.length > 24576) {
      throw const FormatException('Invalid encrypted view');
    }
    final box = SecretBox.fromConcatenation(
      base64.decode(encoded),
      nonceLength: 12,
      macLength: 16,
    );
    final clear = await _cipher.decrypt(
      box,
      secretKey: _key,
      aad: _aad(fields),
    );
    return jsonDecode(utf8.decode(clear)) as JsonMap;
  }

  void _check(JsonMap reply) {
    checkCodeawVersion(reply);
    if (reply['grantId'] != grantId) {
      throw const FormatException('Grant changed');
    }
  }

  Future<CodeawCommandPage> list() async {
    final data = await api.codeawTaskList(deviceId);
    _check(data);
    if (data['proof'] == null) {
      throw const DenException('waiting_for_bridge', 'Waiting for computer');
    }
    final proof = await _open(data['proof'], ['capabilities']);
    final items = <JsonMap>[];
    for (final entry in asList(data['commands'])!.take(64)) {
      final row = asMap(entry)!;
      final key = CodeawRef(deviceId, row['key'] as String).id;
      final result = asMap(row['result']);
      final item = <String, Object?>{
        'key': key,
        'kind': row['kind'],
        'resource': row['resource'],
        'expectedRevision': row['expectedRevision'],
        'expiresAt': row['expiresAt'],
        'delivery': row['delivery'],
        'deliveryRevision': row['deliveryRevision'],
      };
      if (result != null) {
        final runId = CodeawRef(deviceId, row['runId'] as String).id;
        final revision = result['revision'] as int;
        final state = result['state'] as String;
        final clear = await _open(result['box'], [
          'result',
          key,
          runId,
          revision,
          state,
        ]);
        item.addAll({
          'runId': runId,
          'state': state,
          'revision': revision,
          'view': clear,
        });
      }
      items.add(item);
    }
    return (
      personal: proof['personal'] == true,
      items: items,
      observedAt: data['observedAt'] as int?,
    );
  }

  /// Seal once before POST. A network failure leaves the caller with the
  /// original key. Reconcile against list() instead of dispatching another job.
  Future<JsonMap> prepare({
    required String key,
    required String kind,
    required String resource,
    required int expectedRevision,
    required int expiresAt,
    required JsonMap content,
  }) async {
    CodeawRef(deviceId, key);
    if (kind == 'create') {
      if (resource != 'personal' || expectedRevision != 0) {
        throw const FormatException('Invalid executor');
      }
    } else {
      CodeawRef(deviceId, resource);
      if (expectedRevision <= 0 ||
          !const {'followup', 'cancel', 'approve', 'answer'}.contains(kind)) {
        throw const FormatException('Invalid control');
      }
    }
    final box = await _cipher.encrypt(
      utf8.encode(jsonEncode(content)),
      secretKey: _key,
      aad: _aad(['command', key, kind, resource, expectedRevision, expiresAt]),
    );
    return {
      'v': 1,
      'grantId': grantId,
      'key': key,
      'kind': kind,
      'resource': resource,
      'expectedRevision': expectedRevision,
      'expiresAt': expiresAt,
      'box': base64.encode(box.concatenation()),
    };
  }

  Future<void> submit(JsonMap envelope) async {
    _check(envelope);
    final reply = await api.codeawSubmit(deviceId, envelope);
    _check(reply);
    if (reply['key'] != envelope['key'] || !validDelivery(reply)) {
      throw const FormatException('Mismatched acknowledgement');
    }
  }

  Future<void> withdraw(String key) async {
    final reply = await api.codeawWithdraw(deviceId, grantId, key);
    _check(reply);
    if (reply['key'] != key || reply['delivery'] != 'withdrawn') {
      throw const FormatException('Not withdrawn');
    }
  }
}
