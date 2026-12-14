part of 'den_client.dart';

/// The viewer token identifies this one client of the pairing, never an
/// account-wide sync namespace. Do not replay a POST after an uncertain result.
extension CodeawMemoryClient on DenClient {
  Future<JsonMap> sharedMemory(
    String deviceId,
    String grantId,
    String method,
    JsonMap parameters,
  ) async {
    final base = 'v1/codeaw/devices/${codeawDeviceId(deviceId)}/memory';
    final local =
        server.scheme == 'http' &&
        const {'127.0.0.1', '::1'}.contains(server.host);
    if (server.scheme != 'https' && !local ||
        server.hasQuery ||
        server.userInfo.isNotEmpty ||
        server.hasFragment ||
        server.host.isEmpty ||
        token == null ||
        parameters['grantId'] != codeawDeviceId(grantId)) {
      throw const FormatException('Unauthorised collection');
    }
    final write = method == 'change' || method == 'manage';
    final String route;
    switch (method) {
      case 'list':
      case 'change':
        route = base;
      case 'collections':
      case 'manage':
        route = '$base/collections';
      case 'history':
        final ref = CodeawRef(deviceId, parameters['id'] as String);
        route = '$base/${ref.id}/history';
      default:
        throw const FormatException('Unknown action');
    }
    final request = http.Request(write ? 'POST' : 'GET', url(route))
      ..followRedirects = false
      ..headers.addAll(_headers(json: write));
    if (write) {
      const common = {'v', 'action', 'id', 'grantId', 'expected'};
      final keys = switch (parameters['action']) {
        'link' || 'unlink' || 'erase' when method == 'manage' => {
          'v',
          'action',
          'collectionId',
          'grantId',
          'expected',
        },
        'put' => {...common, 'operation', 'kind', 'value'},
        'delete' => {...common, 'operation'},
        'accept' => common,
        _ => throw const FormatException('Unknown operation'),
      };
      if (method == 'manage') {
        codeawDeviceId(parameters['collectionId']);
        if (!keys.contains('collectionId')) {
          throw const FormatException('Invalid action');
        }
      }
      if (!keys.containsAll(parameters.keys) ||
          parameters.length != keys.length) {
        throw const FormatException('Unrecognized fields');
      }
      request.body = jsonEncode(parameters);
    }
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 12));
    const limit = 196608;
    if (response.statusCode != 200 ||
        (response.contentLength ?? 0) > limit ||
        response.headers['content-type']?.split(';').first !=
            'application/json') {
      await response.stream.listen(null).cancel();
      if (response.statusCode == 409) return {'conflict': true};
      throw const FormatException('Collection unavailable');
    }
    final data = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 8),
    )) {
      if (data.length + chunk.length > limit ||
          DateTime.now().isAfter(deadline)) {
        throw const FormatException('Collection unavailable');
      }
      data.add(chunk);
    }
    final result = jsonDecode(utf8.decode(data.takeBytes())) as JsonMap;
    checkCodeawVersion(result);
    if (result['grantId'] != grantId ||
        (method == 'manage' &&
            (result['action'] != parameters['action'] ||
                result['collectionId'] != parameters['collectionId'])) ||
        (const {'list', 'collections', 'manage'}.contains(method)
            ? result['deviceId'] != deviceId
            : result['id'] != parameters['id'])) {
      throw const FormatException('Collection changed');
    }
    return result;
  }
}
