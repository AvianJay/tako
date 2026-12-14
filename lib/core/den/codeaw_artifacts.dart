part of 'den_client.dart';

const _artifactLimit = 8 * 1024 * 1024;
final _artifactDigest = RegExp(r'^[0-9a-f]{64}$');
final _artifactExt = RegExp(
  r'\.(txt|md|csv|pdf|png|jpg|jpeg|webp|docx|xlsx|pptx|zip)$',
  caseSensitive: false,
);
final _unsafeName = RegExp(
  r'[/\\:*?"<>|\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]|^(?:con|prn|aux|nul|com[0-9]|lpt[0-9])\.',
  caseSensitive: false,
);
Never _artifactError() => throw const FormatException('Invalid artifact');

/// Only a recipient-specific alias and a validated basename. Never a URL,
/// workspace path, tool argument or attachment in a synced conversation.
final class CodeawArtifact {
  const CodeawArtifact._(
    this.run,
    this.grantId,
    this.id,
    this.name,
    this.size,
    this.digest,
    this.expiresAt,
  );
  final CodeawRef run;
  final String grantId;
  final String id;
  final String name;
  final int size;
  final String digest;
  final DateTime expiresAt;
  bool get expired => !expiresAt.isAfter(DateTime.now());

  factory CodeawArtifact.parse(String deviceId, String grantId, JsonMap info) {
    checkCodeawVersion(info);
    final id = asString(info['artifactId']) ?? _artifactError();
    final ref = CodeawRef(
      deviceId,
      asString(info['runId']) ?? _artifactError(),
    );
    CodeawRef(deviceId, id);
    final name = asString(info['name']) ?? _artifactError();
    final size = info['size'];
    final digest = asString(info['sha256']) ?? _artifactError();
    final exp = info['expiresAt'];
    if (info.length != 7 ||
        name.isEmpty ||
        name.length > 128 ||
        name.startsWith('.') ||
        name.trim() != name ||
        _unsafeName.hasMatch(name) ||
        !_artifactExt.hasMatch(name) ||
        size is! int ||
        size < 1 ||
        size > _artifactLimit ||
        !_artifactDigest.hasMatch(digest) ||
        exp is! int ||
        exp <= 0 ||
        exp > 8640000000000000) {
      _artifactError();
    }
    return CodeawArtifact._(
      ref,
      codeawDeviceId(grantId),
      id,
      name,
      size,
      digest,
      DateTime.fromMillisecondsSinceEpoch(exp, isUtc: true),
    );
  }
}

extension CodeawArtifactClient on DenClient {
  Future<Uint8List> _artifactRequest(
    String deviceId,
    int limit, [
    CodeawArtifact? item,
  ]) async {
    final local =
        server.scheme == 'http' &&
        const {'127.0.0.1', '::1'}.contains(server.host);
    if (server.scheme != 'https' && !local ||
        server.hasQuery ||
        server.hasFragment ||
        server.userInfo.isNotEmpty ||
        server.host.isEmpty ||
        token == null) {
      _artifactError();
    }
    final base = 'v1/codeaw/devices/${codeawDeviceId(deviceId)}/artifacts';
    final request =
        http.Request(
            item == null ? 'GET' : 'POST',
            url(item == null ? base : '$base/${item.id}/download'),
          )
          ..followRedirects = false
          ..headers.addAll(_headers(json: item != null));
    if (item != null) {
      request.body = jsonEncode({
        'v': 1,
        'grantId': item.grantId,
        'runId': item.run.id,
        'sha256': item.digest,
      });
    }
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 35));
    final bytes = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    final type = response.headers['content-type']?.split(';').first;
    final expected = item == null
        ? 'application/json'
        : 'application/octet-stream';
    if (response.statusCode != 200 ||
        type != expected ||
        (response.contentLength ?? 0) > limit) {
      await response.stream.listen(null).cancel();
      throw DenException(
        'artifact_unavailable',
        'Artifact unavailable',
        status: response.statusCode,
      );
    }
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 10),
    )) {
      if (bytes.length + chunk.length > limit ||
          DateTime.now().isAfter(deadline)) {
        _artifactError();
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<List<CodeawArtifact>> codeawArtifacts(String deviceId) async {
    final data =
        asMap(
          jsonDecode(utf8.decode(await _artifactRequest(deviceId, 32768))),
        ) ??
        _artifactError();
    checkCodeawVersion(data);
    final grantId = codeawDeviceId(data['grantId']);
    final items = asList(data['artifacts']);
    if (data.length != 4 ||
        data['deviceId'] != deviceId ||
        items == null ||
        items.length > 16) {
      _artifactError();
    }
    final result = [
      for (final entry in items)
        CodeawArtifact.parse(
          deviceId,
          grantId,
          asMap(entry) ?? _artifactError(),
        ),
    ];
    if (result.map((a) => a.id).toSet().length != result.length) {
      _artifactError();
    }
    return result.where((a) => !a.expired).toList();
  }

  Future<Uint8List> downloadCodeawArtifact(CodeawArtifact item) async {
    if (item.expired) _artifactError();
    final data = await _artifactRequest(item.run.deviceId, item.size, item);
    if (item.expired ||
        data.length != item.size ||
        sha256.convert(data).toString() != item.digest) {
      _artifactError();
    }
    return data;
  }
}
