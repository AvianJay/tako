import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/den/codeaw.dart';
import '../../core/den/den_client.dart';
import '../../platform/codeaw_artifact_export.dart';

class CodeawArtifactsButton extends StatelessWidget {
  const CodeawArtifactsButton({
    super.key,
    required this.api,
    required this.device,
  });
  final DenClient api;
  final CodeawDevice device;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    icon: const Icon(Icons.folder_shared_outlined),
    label: const Text('已分享的檔案'),
    onPressed: () => Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CodeawArtifactsScreen(api: api, device: device),
      ),
    ),
  );
}

/// This screen has no chat, file provider or workspace side effects. Each
/// download needs a deliberate tap and is checked before rendering/export.
class CodeawArtifactsScreen extends StatefulWidget {
  const CodeawArtifactsScreen({
    super.key,
    required this.api,
    required this.device,
    this.save = saveCodeawArtifact,
  });
  final DenClient api;
  final CodeawDevice device;
  final Future<bool> Function(String, Uint8List) save;

  @override
  State<CodeawArtifactsScreen> createState() => _CodeawArtifactsScreenState();
}

class _CodeawArtifactsScreenState extends State<CodeawArtifactsScreen> {
  late final AppLifecycleListener _lifecycle;
  List<CodeawArtifact>? _items;
  CodeawArtifact? _selected;
  Uint8List? _preview;
  Timer? _expiry;
  Timer? _refresh;
  bool _busy = false;
  bool _active = true;
  String? _error;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onHide: () {
        _active = false;
        setState(_clear);
      },
      onResume: () {
        _active = true;
        unawaited(_load());
      },
    );
    _refresh = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_active && !_busy) unawaited(_load());
    });
    unawaited(_load());
  }

  void _clear() {
    ++_epoch;
    _busy = false;
    _expiry?.cancel();
    _items = null;
    _selected = null;
    _preview = null;
    _error = null;
  }

  @override
  void dispose() {
    _clear();
    _lifecycle.dispose();
    _refresh?.cancel();
    super.dispose();
  }

  bool _current(int epoch) => mounted && _active && epoch == _epoch;

  bool _same(CodeawArtifact item, CodeawArtifact other) =>
      item.id == other.id &&
      item.run == other.run &&
      item.grantId == other.grantId &&
      item.digest == other.digest &&
      item.size == other.size &&
      item.name == other.name &&
      item.expiresAt == other.expiresAt &&
      !other.expired;

  Future<void> _load() async {
    if (!_active || _busy) return;
    final epoch = ++_epoch;
    try {
      final items = await widget.api.codeawArtifacts(widget.device.id);
      if (!_current(epoch)) return;
      setState(() {
        _items = items;
        _error = null;
        if (_selected case final item?) {
          if (!items.any((a) => _same(a, item))) {
            _selected = null;
            _preview = null;
          }
        }
      });
      _expiry?.cancel();
      if (items.isNotEmpty) {
        final first = items
            .map((a) => a.expiresAt)
            .reduce((a, b) => a.isBefore(b) ? a : b);
        _expiry = Timer(first.difference(DateTime.now()), () {
          if (!mounted || !_active) return;
          setState(_clear);
          unawaited(_load());
        });
      }
    } on Object {
      if (_current(epoch)) {
        setState(() {
          _clear();
          _error = '無法取得清單，請檢查分享授權或重新整理。';
        });
      }
    }
  }

  Future<void> _download(CodeawArtifact item) async {
    if (_busy || !_active || item.expired) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _error = null;
      _selected = null;
      _preview = null;
    });
    try {
      final bytes = await widget.api.downloadCodeawArtifact(item);
      if (!_current(epoch) || item.expired) return;
      setState(() {
        _selected = item;
        _preview = bytes;
      });
    } on Object {
      if (_current(epoch)) {
        setState(() => _error = '檔案未通過驗證、已撤銷或電腦未回應。請確認 Bridge 在線並重新整理。');
      }
    } finally {
      if (_current(epoch)) setState(() => _busy = false);
    }
  }

  Future<void> _export(CodeawArtifact item, Uint8List bytes) async {
    if (_busy || !_active || item.expired) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // Don't present a stale save action after revocation.
      final current = await widget.api.codeawArtifacts(widget.device.id);
      if (!_current(epoch)) return;
      if (!current.any((a) => _same(a, item))) throw const FormatException();
      final saved = await widget.save(item.name, bytes);
      if (mounted && _current(epoch) && saved) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已儲存檔案')));
      }
    } on Object {
      if (_current(epoch)) {
        setState(() {
          _clear();
          _error = '未能儲存，請檢查授權及儲存位置。';
        });
      }
    } finally {
      if (_current(epoch)) setState(() => _busy = false);
    }
  }

  Widget _content(CodeawArtifact item, Uint8List bytes) {
    final ext = item.name.split('.').last.toLowerCase();
    if (const {'jpg', 'jpeg', 'png', 'webp'}.contains(ext)) {
      return Image.memory(
        bytes,
        cacheWidth: 720,
        height: 240,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Text('無法預覽圖片'),
      );
    }
    if (const {'txt', 'md', 'csv'}.contains(ext)) {
      const cap = 8192;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (bytes.length > cap) const Text('只預覽前 8 KiB'),
          SelectableText(
            utf8.decode(bytes.take(cap).toList(), allowMalformed: true),
          ),
        ],
      );
    }
    return const Text('此格式不會自動開啟，請先儲存後再查看。');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('已分享的檔案'),
      actions: [
        IconButton(
          onPressed: _busy ? null : _load,
          tooltip: '重新整理',
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              widget.device.name,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text('配對：${widget.device.id}'),
            if (_items case final items? when items.isNotEmpty)
              Text('收件授權：${items.first.grantId}'),
            const SizedBox(height: 8),
            const Text('點選檔案才會向電腦要求此版本。Den 管理者可以讀取傳輸內容。請只儲存可信檔案。'),
            if (_error case final error?)
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (_busy || _items == null && _error == null)
              const LinearProgressIndicator(),
            if (_items?.isEmpty == true)
              const ListTile(title: Text('目前沒有分享中的檔案')),
            for (final item in _items ?? <CodeawArtifact>[])
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ListTile(
                      title: Text(item.name),
                      subtitle: Text(
                        'Run ${item.run.id.substring(0, 8)} · ${item.size} B\n有效至 ${item.expiresAt.toLocal().toString().substring(0, 16)}',
                      ),
                      trailing: const Icon(Icons.download_outlined),
                      enabled: !_busy && !item.expired,
                      onTap: () => _download(item),
                    ),
                    if (_preview case final bytes?
                        when _selected?.id == item.id)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              '已驗證 SHA-256：${item.digest}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            FilledButton.tonalIcon(
                              label: const Text('儲存到裝置'),
                              icon: const Icon(Icons.save_alt),
                              onPressed: _busy
                                  ? null
                                  : () => _export(item, bytes),
                            ),
                            _content(item, bytes),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    ),
  );
}
