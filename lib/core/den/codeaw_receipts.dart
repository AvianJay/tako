import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../util/json.dart';
import 'codeaw.dart';
import 'codeaw_commands.dart';
import 'den_client.dart';

/// A write-ahead intent, not a queue. No prompt, approval payload, ciphertext,
/// bearer, or reusable key is ever put in this record. It cannot be replayed.
final class CodeawReceipt {
  CodeawReceipt(String device, JsonMap envelope)
    : child = null,
      deviceId = codeawDeviceId(device),
      grantId = codeawDeviceId(envelope['grantId']),
      key = CodeawRef(device, envelope['key'] as String).id,
      kind = envelope['kind'] as String,
      resource = envelope['resource'] as String,
      revision = envelope['expectedRevision'] as int,
      expiresAt = envelope['expiresAt'] as int {
    checkCodeawVersion(envelope);
    if (expiresAt <= 0 ||
        expiresAt > 8640000000000000 ||
        (kind == 'create'
            ? resource != 'personal' || revision != 0
            : !const {
                    'followup',
                    'cancel',
                    'approve',
                    'answer',
                  }.contains(kind) ||
                  revision <= 0 ||
                  CodeawRef(device, resource).id != resource)) {
      throw const FormatException('Invalid command receipt');
    }
  }

  CodeawReceipt.delegation(String device, JsonMap row)
    : deviceId = codeawDeviceId(device),
      grantId = codeawDeviceId(row['grantId']),
      key = CodeawRef(device, row['key'] as String).id,
      kind = 'delegate',
      resource = CodeawRef(device, row['resource'] as String).id,
      child = CodeawRef(device, row['child'] as String).id,
      revision = 0,
      expiresAt = row['expiresAt'] as int {
    checkCodeawVersion(row);
    if (expiresAt <= 0 ||
        expiresAt > 8640000000000000 ||
        {key, resource, child}.length != 3) {
      throw const FormatException('Invalid delegation receipt');
    }
  }

  final String? child;
  final String deviceId, grantId, key, kind, resource;
  final int revision, expiresAt;

  JsonMap toJson() => {
    'v': 1,
    'deviceId': deviceId,
    'grantId': grantId,
    'key': key,
    'kind': kind,
    'resource': resource,
    'child': ?child,
    'expectedRevision': revision,
    'expiresAt': expiresAt,
  };

  bool _matches(JsonMap row) =>
      row['key'] == key &&
      row['kind'] == kind &&
      row['resource'] == resource &&
      row['expectedRevision'] == revision &&
      row['expiresAt'] == expiresAt &&
      CodeawTasks.validDelivery(row);
}

/// One unresolved command per target, including across grant rotation. All
/// records are AEAD-sealed under a subkey of this login's 256-bit, vault-held
/// Den token. Android's secure-storage plugin uses SharedPreferences.apply();
/// a successful write/read-back there is not a disk barrier. Flush and rename
/// a small encrypted file outside the workspace *before* issuing a command.
final class CodeawReceipts {
  CodeawReceipts._(this._file, this._secret, this._delegation);
  final bool _delegation;

  static const vault = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: false),
  );
  @visibleForTesting
  static Future<Directory> Function() directory =
      getApplicationSupportDirectory;

  static Future<void>? _tail;
  static final _cipher = AesGcm.with256bits();
  final File _file;
  final SecretKey _secret;

  static Future<String> _hash(List<String> fields) async {
    final hash = await Sha256().hash(utf8.encode(jsonEncode(fields)));
    return base64Url.encode(hash.bytes);
  }

  static Future<CodeawReceipts> open(
    DenClient api, {
    bool delegation = false,
  }) async {
    final domain = delegation
        ? 'connected.delegations.v1'
        : 'connected.receipts.v1';
    final token = api.token;
    if (token == null || token.isEmpty) throw StateError('Sign in first');
    if (kIsWeb) throw UnsupportedError('Native receipt storage required');
    final origin = api.server.toString();
    final session = await _hash([origin, token]);
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(utf8.encode(token)),
      nonce: utf8.encode('tako.$domain'),
      info: utf8.encode(origin),
    );
    final file = File(p.join((await directory()).path, '$domain.$session'));
    return CodeawReceipts._(file, key, delegation);
  }

  // Preserve existing 3C enrollment keys.
  static Future<String> secretKey(
    DenClient api,
    String device,
    String grant,
  ) async =>
      'connected.${await _hash([api.server.toString(), device, grant, api.token!])}';

  Future<T> _locked<T>(Future<T> Function() fn) async {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      if (previous != null) await previous;
      return await fn();
    } finally {
      if (_tail == done.future) _tail = null;
      done.complete();
    }
  }

  Future<List<CodeawReceipt>> _read() async {
    final type = FileSystemEntity.typeSync(_file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return [];
    if (type != FileSystemEntityType.file || _file.lengthSync() > 65536) {
      throw const FormatException('Invalid receipt journal');
    }
    final box = SecretBox.fromConcatenation(
      _file.readAsBytesSync(),
      nonceLength: 12,
      macLength: 16,
    );
    final raw = await _cipher.decrypt(box, secretKey: _secret);
    final entries = (jsonDecode(utf8.decode(raw)) as List<Object?>)
        .cast<JsonMap>();
    final data = [
      for (final entry in entries)
        _delegation
            ? CodeawReceipt.delegation(entry['deviceId'] as String, entry)
            : CodeawReceipt(entry['deviceId'] as String, entry),
    ];
    if (data.map((r) => r.deviceId).toSet().length != data.length) {
      throw const FormatException('Ambiguous command receipts');
    }
    return data;
  }

  Future<void> _write(List<CodeawReceipt> receipts) async {
    if (receipts.isEmpty) {
      _file.deleteSync();
      return;
    }
    final sealed = (await _cipher.encrypt(
      utf8.encode(jsonEncode(receipts)),
      secretKey: _secret,
    )).concatenation();
    if (sealed.length > 65536) throw StateError('Receipt journal full');
    final temp = File('${_file.path}.${CodeawTasks.newKey()}.tmp');
    temp.createSync(exclusive: true);
    try {
      temp.writeAsBytesSync(sealed, flush: true);
      temp.renameSync(_file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }

  Future<CodeawReceipt?> pending(String device) => _locked(
    () async => (await _read()).where((r) => r.deviceId == device).firstOrNull,
  );

  /// Must succeed *before* the sole POST. No insecure or in-memory fallback.
  Future<void> reserve(CodeawReceipt receipt) => _locked(() async {
    final data = await _read();
    if ((receipt.child != null) != _delegation ||
        data.any((r) => r.deviceId == receipt.deviceId)) {
      throw StateError('Unconfirmed command');
    }
    await _write([...data, receipt]);
  });

  /// Compare and clear: a late response cannot erase a newer reservation.
  Future<void> resolve(CodeawReceipt receipt) => _locked(() async {
    final data = await _read();
    final next = data
        .where(
          (r) =>
              r.deviceId != receipt.deviceId ||
              r.grantId != receipt.grantId ||
              r.key != receipt.key,
        )
        .toList();
    if (data.length != next.length) await _write(next);
  });

  /// Absence, deadline passage and grant loss are NOT evidence of failure.
  /// No new command is generated while reading or reconciling the journal.
  Future<CodeawReceipt?> inspect(
    CodeawTasks tasks,
    CodeawCommandPage page,
  ) async {
    final receipt = await pending(tasks.deviceId);
    if (receipt != null &&
        receipt.grantId == tasks.grantId &&
        page.items.where(receipt._matches).length == 1) {
      await resolve(receipt);
      return pending(tasks.deviceId);
    }
    return receipt;
  }

  /// Reconcile only after decrypting the exact sender/receiver, aliases and
  /// deadline. Absence and expiry require explicit acknowledgement in the UI.
  Future<CodeawReceipt?> inspectDelegations(
    CodeawDelegations api,
    List<Delegation> items,
  ) async {
    if (!_delegation) throw StateError('Wrong receipt domain');
    final r = await pending(api.deviceId);
    if (r != null &&
        r.grantId == api.grantId &&
        items.any(
          (i) =>
              i.belongsTo(api) &&
              !i.incoming &&
              i.key == r.key &&
              i.parent == r.resource &&
              i.child == r.child &&
              i.expiresAt == r.expiresAt,
        )) {
      await resolve(r);
      return pending(api.deviceId);
    }
    return r;
  }

  /// Startup, foreground, and SSE reconnect. Only GET with a saved key on
  /// the original login; transport errors leave the durable record in place.
  static Future<void> recover(DenClient api) async {
    try {
      final journal = await open(api);
      final receipts = await journal._locked(journal._read);
      for (final r in receipts) {
        try {
          final key = await vault.read(
            key: await secretKey(api, r.deviceId, r.grantId),
          );
          if (key == null) continue;
          final tasks = CodeawTasks(api, r.deviceId, r.grantId, key);
          await journal.inspect(tasks, await tasks.list());
        } on Object {
          // One offline or revoked target must not suppress other receipts.
        }
      }
    } on Object {
      // The vault may still be locked. Retry on resume or reconnect.
    }
  }
}
