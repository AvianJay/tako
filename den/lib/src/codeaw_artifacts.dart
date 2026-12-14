import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';

import 'api.dart';
import 'codeaw_services.dart';
import 'secrets.dart';

const _scope = 'artifacts:share';
const _maxSize = 8 * 1024 * 1024;
final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _digest = RegExp(r'^[0-9a-f]{64}$');
final _extension = RegExp(
  r'\.(txt|md|csv|pdf|png|jpg|jpeg|webp|docx|xlsx|pptx|zip)$',
  caseSensitive: false,
);
final _badName = RegExp(
  r'[/\\:*?"<>|\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]|^(?:con|prn|aux|nul|com[0-9]|lpt[0-9])\.',
  caseSensitive: false,
);

typedef _Json = Map<String, Object?>;

void _exact(_Json input, Set<String> keys) {
  if (input.length != keys.length ||
      !keys.containsAll(input.keys) ||
      input['v'] is! int ||
      input['v'] != 1) {
    fail(400, 'invalid_request');
  }
}

final class _Demand {
  _Demand(this.artifactId, this.grantId);
  final String artifactId;
  final String grantId;
  final String nonce = randomToken(18);
  final completion = Completer<Uint8List?>();
  bool accepting = true;
}

/// On-demand relay. Only metadata survives a restart. No account-wide blob
/// capability and no shared file URL: the single authorized, waiting viewer
/// must still be authorized when the bytes arrive.
final class CodeawArtifacts {
  CodeawArtifacts(this.services) {
    services.store.db.execute(r'''
      CREATE TABLE IF NOT EXISTS codeaw_artifacts(
        grant_id TEXT NOT NULL REFERENCES codeaw_services(id) ON DELETE CASCADE,
        id TEXT NOT NULL,
        metadata TEXT,
        PRIMARY KEY(grant_id, id)
      ) WITHOUT ROWID;

      -- Withdrawing a projection permanently ends its shares, even if a
      -- subsequent old publisher presents the same alias again.
      CREATE TRIGGER IF NOT EXISTS codeaw_artifacts_withdraw
      AFTER UPDATE OF runs ON codeaw_devices WHEN OLD.runs <> NEW.runs
      BEGIN
        UPDATE codeaw_artifacts SET metadata = NULL
        WHERE grant_id IN (SELECT id FROM codeaw_services WHERE device_id = NEW.id)
          AND metadata IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM json_each(NEW.runs) AS run
            WHERE run.key = json_extract(codeaw_artifacts.metadata, '$.runId')
              AND json_extract(run.value, '$.state') = 'completed'
          );
      END;
    ''');
  }
  final CodeawServices services;
  final _waiting = <String, _Demand>{};
  int _activeUploads = 0;
  static bool handles(Uri url) {
    final p = url.pathSegments;
    return p.length >= 4 &&
        p[0] == 'v1' &&
        p[1] == 'codeaw' &&
        (p[2] == 'self' && p[3] == 'artifacts' ||
            p.length >= 5 && p[2] == 'devices' && p[4] == 'artifacts');
  }

  Future<Response> route(Request request) async {
    if (!handles(request.url) || request.url.hasQuery) fail(404, 'not_found');
    final parts = request.url.pathSegments;
    final header = request.headers['authorization'] ?? '';
    if (!header.startsWith('Bearer ')) fail(401, 'unauthorized');
    final token = header.substring(7);
    final publisher = parts[2] == 'self';
    ServiceGrant check() => publisher
        ? services.publisher(token, _scope)
        : services.viewer(token, parts[3], _scope);
    final grant = check();
    services.store.db.execute(
      r"UPDATE codeaw_artifacts SET metadata=NULL WHERE grant_id=? AND metadata IS NOT NULL AND json_extract(metadata,'$.expiresAt')<=?",
      [grant.grantId, now()],
    );
    final path = parts.skip(publisher ? 4 : 5).toList();
    final method = request.method;
    if (path.isEmpty && method == 'GET' && !publisher) {
      final selected = _runs(grant);
      final entries = <_Json>[];
      for (final row in services.store.db.select(
        'SELECT metadata FROM codeaw_artifacts WHERE grant_id=? AND metadata IS NOT NULL',
        [grant.grantId],
      )) {
        final info = jsonDecode(row['metadata'] as String) as _Json;
        if ((info['expiresAt'] as int) > now() &&
            selected.contains(info['runId'])) {
          entries.add(info);
        }
      }
      return json({
        'v': 1,
        'deviceId': grant.deviceId,
        'grantId': grant.grantId,
        'artifacts': entries,
      });
    }
    if (publisher &&
        path.length == 1 &&
        path.first == 'pending' &&
        method == 'GET') {
      final demand = _waiting[grant.grantId];
      return json({
        'v': 1,
        'requests': [
          if (demand != null &&
              demand.accepting &&
              _visible(grant, demand.artifactId) != null)
            {'artifactId': demand.artifactId, 'requestId': demand.nonce},
        ],
      });
    }
    if (path.isEmpty || !_uuid.hasMatch(path.first)) fail(404, 'not_found');
    final id = path.first;
    if (publisher && path.length == 1 && method == 'PUT') {
      final input = await body(request, max: 2048);
      return _offer(check(), id, input);
    }
    if (publisher && path.length == 1 && method == 'DELETE') {
      // Tombstones block a delayed metadata PUT, including after reconnect.
      _put(grant, id, null);
      final demand = _waiting[grant.grantId];
      if (demand != null &&
          demand.artifactId == id &&
          !demand.completion.isCompleted) {
        demand.completion.complete(null);
      }
      return _ok();
    }
    if (!publisher &&
        path.length == 2 &&
        path[1] == 'download' &&
        method == 'POST') {
      final input = await body(request, max: 512);
      _exact(input, {'v', 'grantId', 'runId', 'sha256'});
      final info = _visible(check(), id);
      if (info == null ||
          input['grantId'] != grant.grantId ||
          input['runId'] != info['runId'] ||
          input['sha256'] != info['sha256']) {
        fail(404, 'not_found');
      }
      if (_waiting.containsKey(grant.grantId) || _waiting.length >= 16) {
        fail(429, 'busy');
      }
      services.auth.limiter.check(
        'artifacts:fetch:${grant.grantId}',
        limit: 24,
      );
      final demand = _Demand(id, grant.grantId);
      _waiting[grant.grantId] = demand;
      try {
        final bytes = await demand.completion.future.timeout(
          const Duration(seconds: 25),
          onTimeout: () => null,
        );
        final valid = check();
        if (valid.grantId != demand.grantId || _visible(valid, id) == null) {
          fail(404, 'not_found');
        }
        if (bytes == null) fail(504, 'source_unavailable');
        return Response.ok(
          bytes,
          headers: {
            'content-type': 'application/octet-stream',
            'x-content-type-options': 'nosniff',
            'content-disposition': 'attachment',
            'cache-control': 'private, no-store',
          },
        );
      } finally {
        _waiting.remove(grant.grantId);
      }
    }
    if (publisher &&
        path.length == 3 &&
        path[1] == 'content' &&
        method == 'PUT') {
      final demand = _waiting[grant.grantId];
      final info = _visible(grant, id);
      if (demand == null ||
          demand.nonce != path[2] ||
          demand.artifactId != id ||
          !demand.accepting ||
          info == null) {
        fail(404, 'not_found');
      }
      if (_activeUploads >= 4) fail(429, 'busy');
      final size = info['size'] as int;
      if (request.headers['content-type'] != 'application/octet-stream' ||
          request.contentLength != size) {
        fail(400, 'invalid_size');
      }
      demand.accepting = false;
      _activeUploads++;
      try {
        final buffer = BytesBuilder(copy: false);
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        await for (final chunk in request.read().timeout(
          const Duration(seconds: 10),
        )) {
          if (DateTime.now().isAfter(deadline) ||
              buffer.length + chunk.length > size) {
            fail(400, 'invalid_size');
          }
          buffer.add(chunk);
        }
        final bytes = buffer.takeBytes();
        if (bytes.length != size ||
            sha256.convert(bytes).toString() != info['sha256']) {
          fail(400, 'hash_mismatch');
        }
        final valid = check();
        if (valid.grantId != demand.grantId ||
            _waiting[valid.grantId] != demand ||
            _visible(valid, id) == null ||
            demand.completion.isCompleted) {
          fail(404, 'not_found');
        }
        demand.completion.complete(bytes);
        return _ok();
      } on TimeoutException {
        fail(408, 'upload_timeout');
      } finally {
        _activeUploads--;
        if (!demand.completion.isCompleted) demand.completion.complete(null);
      }
    }
    fail(404, 'not_found');
  }

  Set<String> _runs(ServiceGrant grant) {
    final row = services.store.db.select(
      'SELECT runs FROM codeaw_devices WHERE id=? AND viewer_id=? AND share_runs=1 AND expires_at>?',
      [grant.deviceId, grant.viewerId, now()],
    );
    if (row.isEmpty) fail(404, 'not_found');
    final runs = jsonDecode(row.single['runs'] as String) as _Json;
    return {
      for (final entry in runs.entries)
        if ((entry.value as _Json)['state'] == 'completed') entry.key,
    };
  }

  _Json? _visible(ServiceGrant grant, String id) {
    final rows = services.store.db.select(
      'SELECT metadata FROM codeaw_artifacts WHERE grant_id=? AND id=?',
      [grant.grantId, id],
    );
    if (rows.isEmpty || rows.single['metadata'] == null) return null;
    final info = jsonDecode(rows.single['metadata'] as String) as _Json;
    if ((info['expiresAt'] as int) <= now() ||
        !_runs(grant).contains(info['runId'])) {
      return null;
    }
    return info;
  }

  Response _offer(ServiceGrant grant, String id, _Json input) {
    _exact(input, {
      'v',
      'artifactId',
      'runId',
      'name',
      'size',
      'sha256',
      'expiresAt',
    });
    final name = string(input, 'name', max: 128);
    final size = input['size'];
    final expiresAt = input['expiresAt'];
    final runId = string(input, 'runId');
    if (input['artifactId'] != id ||
        !_uuid.hasMatch(runId) ||
        name.startsWith('.') ||
        name.trim() != name ||
        !_extension.hasMatch(name) ||
        _badName.hasMatch(name) ||
        !_digest.hasMatch(string(input, 'sha256')) ||
        size is! int ||
        size <= 0 ||
        size > _maxSize ||
        expiresAt is! int ||
        expiresAt <= now() ||
        expiresAt > grant.expiresAt ||
        expiresAt > now() + const Duration(hours: 2).inMilliseconds) {
      fail(400, 'invalid_request');
    }
    if (!_runs(grant).contains(runId)) fail(404, 'not_found');
    _put(grant, id, jsonEncode(input));
    return _ok();
  }

  void _put(ServiceGrant grant, String id, String? metadata) {
    final db = services.store.db;
    final rows = db.select(
      'SELECT id,metadata FROM codeaw_artifacts WHERE grant_id=?',
      [grant.grantId],
    );
    final prior = rows.where((row) => row['id'] == id).firstOrNull;
    if (prior == null && rows.length >= 128) fail(409, 'artifact_limit');
    if (metadata != null) {
      if (prior != null) {
        if (prior['metadata'] != metadata) fail(409, 'conflict');
        return;
      }
      if (rows
              .where(
                (r) =>
                    r['metadata'] != null &&
                    ((jsonDecode(r['metadata'] as String) as _Json)['expiresAt']
                            as int) >
                        now(),
              )
              .length >=
          16) {
        fail(409, 'artifact_limit');
      }
    }
    db.execute(
      'INSERT INTO codeaw_artifacts(grant_id,id,metadata) VALUES(?,?,?) '
      'ON CONFLICT(grant_id,id) DO UPDATE SET metadata=excluded.metadata',
      [grant.grantId, id, metadata],
    );
    services.events.publish('codeaw:${grant.viewerId}', 'codeaw', {'v': 1});
  }

  Response _ok() => json({'v': 1, 'ok': true});
}
