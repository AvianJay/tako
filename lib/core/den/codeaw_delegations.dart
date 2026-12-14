part of 'den_client.dart';

/// An immutable authenticated request plus the relay's current receipt.
/// The Den is trusted for sequencing and revocation, *not* for the contents
/// of either an execution request or a successful response.
final class Delegation {
  Delegation._(this._owner, JsonMap item, this.kind, this.text, this.answer)
    : _item = Map.unmodifiable(item);
  final CodeawDelegations _owner;
  final JsonMap _item;
  final String kind, text;
  final String? answer;
  String get key => _item['key'] as String;
  String get parent => _item['parent'] as String;
  String get child => _item['child'] as String;
  String get direction => _item['direction'] as String;
  String get state => _item['state'] as String;
  int get revision => _item['revision'] as int;
  int get expiresAt => _item['expiresAt'] as int;
  bool belongsTo(CodeawDelegations session) => identical(_owner, session);
  bool get incoming => direction == 'toTako';
  bool get active => const {'pending', 'running', 'cancelling'}.contains(state);
  bool get expired => expiresAt <= DateTime.now().millisecondsSinceEpoch;
  bool sameTask(Delegation other) =>
      identical(_owner, other._owner) &&
      _item['box'] == other._item['box'] &&
      key == other.key &&
      parent == other.parent &&
      child == other.child &&
      direction == other.direction &&
      expiresAt == other.expiresAt;
}

/// Only for an explicitly unlocked agents:delegate service. Never takes
/// credentials, endpoint, authority, parent or budgets from the model.
final class CodeawDelegations {
  CodeawDelegations(
    this.api,
    String device,
    String grant,
    String key,
    this.grantExpiry,
  ) : deviceId = codeawDeviceId(device),
      grantId = codeawDeviceId(grant),
      _secret = CodeawReview._key(key) {
    final uri = api.server;
    if (api.token == null ||
        api.token!.isEmpty ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !(uri.scheme == 'https' ||
            uri.scheme == 'http' &&
                const {'127.0.0.1', '::1'}.contains(uri.host))) {
      throw const FormatException('Secure, signed-in Den required');
    }
  }

  final DenClient api;
  final String deviceId, grantId;
  final int grantExpiry;
  final cipher.SecretKey _secret;
  final _cipher = cipher.AesGcm.with256bits();

  static const _attributes = {
    'key',
    'parent',
    'root',
    'child',
    'direction',
    'depth',
    'expiresAt',
    'budget',
    'box',
  };
  static const _states = {
    ('pending', 1),
    ('running', 2),
    ('cancelling', 3),
    ('expired', 2),
    ('cancelled', 2),
    ('declined', 2),
    ('completed', 3),
    ('unknown', 3),
    ('unknown', 4),
    ('cancelled', 4),
  };
  static Never _invalid() =>
      throw const FormatException('Invalid delegation receipt');
  static void _exact(JsonMap data, Set<String> fields) {
    if (data.length != fields.length || !fields.containsAll(data.keys)) {
      _invalid();
    }
  }

  static String _text(Object? text, int length) {
    if (text is! String ||
        text.length > length ||
        text.trim().isEmpty ||
        text.contains('\u0000')) {
      _invalid();
    }
    return text;
  }

  void _check(JsonMap row) {
    final aliases = {
      for (final k in ['key', 'parent', 'child'])
        CodeawRef(deviceId, row[k] as String).id,
    };
    final expiry = row['expiresAt'];
    if (aliases.length != 3 ||
        row['root'] != row['parent'] ||
        !const {'toCodeaw', 'toTako'}.contains(row['direction']) ||
        row['depth'] is! int ||
        row['depth'] != 1 ||
        row['budget'] is! int ||
        row['budget'] != 1 ||
        expiry is! int ||
        expiry <= 0 ||
        expiry > grantExpiry ||
        expiry > DateTime.now().millisecondsSinceEpoch + 120000) {
      _invalid();
    }
  }

  List<int> _aad(JsonMap row, {String? state}) => utf8.encode(
    jsonEncode([
      'connected:v1',
      deviceId,
      grantId,
      state == null ? 'delegate' : 'delegate-result',
      row['key'],
      row['parent'],
      row['root'],
      row['child'],
      row['direction'],
      1,
      row['expiresAt'],
      1,
      ?state,
    ]),
  );

  Future<String> _seal(JsonMap row, JsonMap clear, {String? state}) async {
    final sealed = await _cipher.encrypt(
      utf8.encode(jsonEncode(clear)),
      secretKey: _secret,
      aad: _aad(row, state: state),
    );
    final encoded = base64.encode(sealed.concatenation());
    if (encoded.length > 16384) _invalid();
    return encoded;
  }

  Future<JsonMap> _open(JsonMap row, {String? state}) async {
    final box = row[state == null ? 'box' : 'result'];
    if (box is! String || box.length < 40 || box.length > 16384) _invalid();
    final bytes = base64.decode(box);
    if (base64.encode(bytes) != box) _invalid();
    final clear = await _cipher.decrypt(
      cipher.SecretBox.fromConcatenation(bytes, nonceLength: 12, macLength: 16),
      secretKey: _secret,
      aad: _aad(row, state: state),
    );
    return jsonDecode(utf8.decode(clear)) as JsonMap;
  }

  Future<Delegation> _decode(JsonMap row) async {
    _exact(row, {..._attributes, 'state', 'revision', 'result'});
    _check(row);
    final state = row['state'] as String, revision = row['revision'] as int;
    if (!_states.contains((state, revision))) _invalid();
    final request = await _open(row);
    _exact(request, {'kind', 'text'});
    final kind = request['kind'] as String;
    if (kind != 'text' &&
        !(row['direction'] == 'toTako' && kind == 'question')) {
      _invalid();
    }
    String? answer;
    if (row['result'] != null) {
      if (!{'declined', 'completed', 'unknown', 'cancelled'}.contains(state) ||
          state == 'cancelled' && revision != 4) {
        _invalid();
      }
      final result = await _open(row, state: state);
      _exact(result, {'text'});
      if (state == 'completed') {
        answer = _text(result['text'], 4096);
      } else if (result['text'] != '') {
        _invalid();
      }
    } else if (state == 'completed' ||
        state == 'declined' ||
        (state == 'cancelled' && revision == 4)) {
      _invalid();
    }
    return Delegation._(this, row, kind, _text(request['text'], 1000), answer);
  }

  Future<JsonMap> _wire({String path = '', JsonMap? data}) async {
    if (DateTime.now().millisecondsSinceEpoch >= grantExpiry) _invalid();
    final url = api.url('v1/codeaw/devices/$deviceId/delegations$path');
    final request = http.Request(data == null ? 'GET' : 'POST', url)
      ..followRedirects = false
      ..headers.addAll(api._headers(json: data != null));
    if (data != null) {
      request.body = jsonEncode({'v': 1, 'grantId': grantId, ...data});
    }
    const timeout = Duration(seconds: 8);
    final response = await api._client.send(request).timeout(timeout);
    const limit = 300 * 1024;
    if (response.statusCode != 200 ||
        (response.contentLength ?? 0) > limit ||
        response.headers['content-type']?.split(';').first !=
            'application/json') {
      await response.stream.listen(null).cancel();
      throw DenException(
        'delegation_unavailable',
        'Delegation unavailable',
        status: response.statusCode,
      );
    }
    final bytes = BytesBuilder(copy: false);
    final stop = DateTime.now().add(timeout);
    await for (final chunk in response.stream.timeout(timeout)) {
      if (DateTime.now().isAfter(stop) || bytes.length + chunk.length > limit) {
        _invalid();
      }
      bytes.add(chunk);
    }
    final reply = jsonDecode(utf8.decode(bytes.takeBytes())) as JsonMap;
    _exact(reply, {'v', 'grantId', data == null ? 'items' : 'item'});
    checkCodeawVersion(reply);
    if (reply['grantId'] != grantId ||
        DateTime.now().millisecondsSinceEpoch >= grantExpiry) {
      _invalid();
    }
    return reply;
  }

  Future<List<Delegation>> list() async {
    final items = (await _wire())['items'] as List;
    if (items.length > 8) _invalid();
    final rows = [for (final item in items) await _decode(item as JsonMap)];
    if (rows.expand((r) => [r.key, r.parent, r.child]).toSet().length !=
            3 * rows.length ||
        rows.where((r) => r.active).length > 1) {
      _invalid();
    }
    return rows;
  }

  /// Confirm the original ciphertext as well as the aliases after every await.
  Future<Delegation> current(Delegation original) async =>
      (await list()).singleWhere(original.sameTask);

  Future<Delegation> submit({
    required String key,
    required String parent,
    required String child,
    required int expiresAt,
    required String text,
    required bool Function() live,
  }) async {
    final row = <String, Object?>{
      'key': key,
      'parent': parent,
      'root': parent,
      'child': child,
      'direction': 'toCodeaw',
      'depth': 1,
      'budget': 1,
      'expiresAt': expiresAt,
    };
    _check(row);
    row['box'] = await _seal(row, {'kind': 'text', 'text': _text(text, 1000)});
    if (!live() || DateTime.now().millisecondsSinceEpoch >= expiresAt) {
      _invalid();
    }
    final reply = (await _wire(data: row))['item'] as JsonMap;
    if (!_attributes.every((k) => reply[k] == row[k])) _invalid();
    return _decode(reply);
  }

  Future<Delegation> _change(
    Delegation item,
    String action, {
    required String expected,
    String? answer,
    required bool Function() live,
  }) async {
    if (!identical(item._owner, this) || item.expired) _invalid();
    final fields = <String, Object?>{'revision': item.revision};
    if (action == 'finish') {
      fields['state'] = expected;
      fields['result'] = await _seal(item._item, {
        'text': expected == 'completed' ? _text(answer, 4096) : '',
      }, state: expected);
    }
    if (!live() || item.expired) _invalid();
    final result = await _decode(
      (await _wire(path: '/${item.key}/$action', data: fields))['item']
          as JsonMap,
    );
    if (!result.sameTask(item) ||
        result.revision != item.revision + 1 ||
        result.state != expected ||
        action == 'finish' && result._item['result'] != fields['result']) {
      _invalid();
    }
    return result;
  }

  Future<Delegation> claim(Delegation item, bool Function() live) {
    if (!item.incoming || item.state != 'pending') _invalid();
    return _change(item, 'claim', expected: 'running', live: live);
  }

  Future<Delegation> cancel(Delegation item, bool Function() live) {
    if (item.incoming || !{'pending', 'running'}.contains(item.state)) {
      _invalid();
    }
    return _change(
      item,
      'cancel',
      expected: item.state == 'running' ? 'cancelling' : 'cancelled',
      live: live,
    );
  }

  Future<Delegation> finish(
    Delegation item,
    String state,
    bool Function() live, {
    String? answer,
  }) {
    if (!item.incoming ||
        !const {
          ('pending', 'declined'),
          ('running', 'completed'),
          ('running', 'unknown'),
          ('cancelling', 'cancelled'),
          ('cancelling', 'unknown'),
        }.contains((item.state, state))) {
      _invalid();
    }
    return _change(item, 'finish', expected: state, answer: answer, live: live);
  }
}
