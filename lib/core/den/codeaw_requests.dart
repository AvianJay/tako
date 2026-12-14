part of 'den_client.dart';

/// Handheld side of a single service. Uses only this authenticated DenClient
/// and an exact paired PC. Mobile key material never leaves the device.
final class CodeawReview {
  CodeawReview(this.client, String device, String grant, {String? mobileKey})
    : deviceId = codeawDeviceId(device),
      grantId = codeawDeviceId(grant),
      _secret = mobileKey == null ? null : _key(mobileKey) {
    final uri = client.server;
    if (uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !(uri.scheme == 'https' ||
            uri.scheme == 'http' &&
                const {'127.0.0.1', '::1'}.contains(uri.host))) {
      throw const FormatException('Secure Den required');
    }
  }
  final String deviceId, grantId;
  final DenClient client;
  final cipher.SecretKey? _secret;
  bool get mobile => _secret != null;
  String get _base =>
      'v1/codeaw/devices/$deviceId/${mobile ? "mobile" : "connectors"}';
  final _algorithm = cipher.AesGcm.with256bits();
  static cipher.SecretKey _key(String key) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(key)) {
      throw const FormatException('Invalid key');
    }
    final bytes = base64Url.decode(base64Url.normalize(key));
    if (base64Url.encode(bytes).replaceAll('=', '') != key) {
      throw const FormatException('Invalid key');
    }
    return cipher.SecretKey(bytes);
  }

  List<int> _aad(String purpose, String key, int expiresAt) => utf8.encode(
    jsonEncode([
      'connected:mobile:v1',
      deviceId,
      grantId,
      purpose,
      key,
      expiresAt,
    ]),
  );
  Future<String> _seal(
    String purpose,
    String key,
    int expiresAt,
    JsonMap clear,
  ) async {
    final bytes = utf8.encode(jsonEncode(clear));
    if (bytes.length > 12000) throw const FormatException('Oversized response');
    final box = await _algorithm.encrypt(
      bytes,
      secretKey: _secret!,
      aad: _aad(purpose, key, expiresAt),
    );
    return base64.encode(box.concatenation());
  }

  void _check(JsonMap reply) {
    checkCodeawVersion(reply);
    if (reply['grantId'] != grantId) {
      throw const FormatException('Grant changed');
    }
  }

  JsonMap get _identity => {'v': 1, 'grantId': grantId};

  Future<void> advertise(
    List<String> actions,
    List<String> shortcuts,
    int grantExpiry,
  ) async {
    if (!mobile) throw StateError('No mobile key');
    final expiresAt = (DateTime.now().millisecondsSinceEpoch + 45000).clamp(
      0,
      grantExpiry,
    );
    final box = await _seal('presence', '', expiresAt, {
      'actions': actions,
      'shortcuts': shortcuts,
    });
    final reply = await client._send('PUT', _base, {
      ..._identity,
      'box': box,
      'expiresAt': expiresAt,
    });
    _check(reply);
    if (reply['ok'] != true) {
      throw const FormatException('Presence not accepted');
    }
  }

  Future<List<CapabilityRequest>> list() async {
    final data = await client._send('GET', _base);
    _check(data);
    final rows = <CapabilityRequest>[];
    for (final item in asList(data['requests'])!.take(8)) {
      final row = asMap(item)!;
      final id = CodeawRef(deviceId, row['key'] as String).id;
      final expiry = row['expiresAt'] as int;
      final digest = row['digest'] as String;
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
          row['state'] != 'pending' ||
          row['revision'] != 1 ||
          expiry <= DateTime.now().millisecondsSinceEpoch) {
        continue;
      }
      var payload = asMap(row['payload'])!;
      if (mobile) {
        final value = payload['box'] as String;
        if (value.length > 16384) throw const FormatException('Too large');
        final box = cipher.SecretBox.fromConcatenation(
          base64.decode(value),
          nonceLength: 12,
          macLength: 16,
        );
        final clear = await _algorithm.decrypt(
          box,
          secretKey: _secret!,
          aad: _aad('request', id, expiry),
        );
        payload = jsonDecode(utf8.decode(clear)) as JsonMap;
        final text = payload['text'];
        if (payload.length != 2 ||
            !const {
              'notify',
              'question',
              'attachment',
              'shortcut',
            }.contains(payload['kind']) ||
            text is! String ||
            text.trim().isEmpty ||
            RegExp(
              r'[\x00-\x08\x0b\x0c\x0e-\x1f\u202a-\u202e\u2066-\u2069]',
            ).hasMatch(text) ||
            text.length > 500) {
          throw const FormatException('Unsupported request');
        }
      } else if (payload['arguments'] is! JsonMap ||
          payload['name'] is! String ||
          payload['origin'] is! String ||
          payload['tool'] is! String) {
        throw const FormatException('Invalid connector');
      }
      rows.add(
        CapabilityRequest._(
          this,
          id,
          expiry,
          digest,
          Map.unmodifiable(payload),
        ),
      );
    }
    return rows;
  }
}

final class CapabilityRequest {
  const CapabilityRequest._(
    this._review,
    this.key,
    this.expiresAt,
    this.digest,
    this.data,
  );
  final CodeawReview _review;
  final String key, digest;
  final int expiresAt;
  final JsonMap data;
  bool get expired => DateTime.now().millisecondsSinceEpoch >= expiresAt;
  String get kind => _review.mobile ? data['kind'] as String : 'connector';
  String get prompt => data['text'] as String;
  Future<String> _reply(String operation, int rev, JsonMap body) async {
    if (expired) throw const FormatException('Expired');
    final r = await _review.client
        ._send('POST', '${_review._base}/$key/$operation', {
          ..._review._identity,
          'digest': digest,
          'revision': rev,
          'expiresAt': expiresAt,
          ...body,
        });
    _review._check(r);
    if (r['key'] != key ||
        r['digest'] != digest ||
        r['expiresAt'] != expiresAt ||
        r['revision'] is! int ||
        (r['revision'] as int) <= rev ||
        (_review.mobile && r['revision'] != rev + 1)) {
      throw const FormatException('Stale decision');
    }
    return r['state'] as String;
  }

  Future<String> decide(bool allow) async {
    final state = await _reply('decide', 1, {'allow': allow});
    if (!allow && state != 'declined' ||
        allow && _review.mobile && state != 'dispatching') {
      throw const FormatException('Lease declined');
    }
    return state;
  }

  Future<void> complete(JsonMap data) async {
    final box = await _review._seal('result', key, expiresAt, data);
    if (await _reply('complete', 2, {'box': box}) != 'returned') {
      throw const FormatException('Not received');
    }
  }
}
