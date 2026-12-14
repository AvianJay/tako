import 'package:flutter/material.dart';

import '../../core/den/codeaw.dart';
import '../../core/den/den_client.dart';
import '../../core/util/json.dart';

/// Viewer-only controls. No plaintext is loaded to list detached collections.
/// Changing audience expires the old service and requires fresh pairing proof.
class MemoryCollections extends StatefulWidget {
  const MemoryCollections({
    super.key,
    required this.api,
    required this.device,
    required this.grantId,
  });
  final DenClient api;
  final CodeawDevice device;
  final String grantId;
  @override
  State<MemoryCollections> createState() => _CollectionsState();
}

class _CollectionsState extends State<MemoryCollections> {
  static const _labels = {'link': '重新連結', 'unlink': '解除連結', 'erase': '永久刪除'};
  late Future<List<JsonMap>> _rows = _load();
  bool _busy = false;
  Future<List<JsonMap>> _load() async {
    final result = await widget.api.sharedMemory(
      widget.device.id,
      widget.grantId,
      'collections',
      {'grantId': widget.grantId},
    );
    final rows = (result['collections'] as List).cast<JsonMap>();
    if (rows.length > 64) throw const FormatException();
    for (final row in rows) {
      codeawDeviceId(row['collectionId']);
      codeawDeviceId(row['lastDeviceId']);
      if (row['attached'] is! bool ||
          row['count'] is! int ||
          row['generation'] is! int ||
          row['attached'] == true && row['lastDeviceId'] != widget.device.id) {
        throw const FormatException();
      }
    }
    return rows;
  }

  Future<void> _change(String action, JsonMap row) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final detail = switch (action) {
        'unlink' => '停止兩端存取，保留集合、版本和刪除紀錄。若要恢復或永久刪除，需先重新授權記憶服務。',
        'link' => '這會把整份集合連至下方電腦。需重新授權後該電腦才能讀取，所有版本須重新確認。請確定是你信任的裝置。',
        _ => '永久移除這份已解除連結的集合和所有版本紀錄。無法復原。已另存的副本和備份不會一起移除。',
      };
      final allow = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('${_labels[action]}？'),
          scrollable: true,
          content: Text(
            '$detail\n\n集合：${row["collectionId"]}\n${row["count"]} 筆 · 原配對：${row["lastDeviceId"]}\nDen：${widget.api.server}'
            '${action == "link" ? "\n新配對：${widget.device.name} · ${widget.device.id}" : ""}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('確認${_labels[action]}'),
            ),
          ],
        ),
      );
      if (!mounted || allow != true) return;
      final result = await widget.api
          .sharedMemory(widget.device.id, widget.grantId, 'manage', {
            'v': 1,
            'action': action,
            'grantId': widget.grantId,
            'collectionId': row['collectionId'],
            'expected': row['generation'],
          });
      if (!mounted) return;
      if (result['conflict'] == true) throw const FormatException();
      if (action != 'erase') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已變更連結並撤銷本次授權。請重新授權記憶服務。')),
        );
        Navigator.pop(context, true);
      } else {
        setState(() {
          _rows = _load();
        });
      }
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('無法確認變更，請重新檢查集合與授權。')));
      setState(() {
        _rows = _load();
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('管理長期共享集合')),
    body: FutureBuilder<List<JsonMap>>(
      future: _rows,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const Center(child: Text('無法讀取，請檢查授權及 Den 版本。'));
        }
        final rows = snapshot.data;
        if (rows == null) {
          return const Center(child: CircularProgressIndicator());
        }
        final paired = rows.any((r) => r['attached'] == true);
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              '集合留在 Den，不會因為 24 小時授權到期而刪除。只有原 Tako 裝置能管理；換手機或登出前請先處理。',
            ),
            if (rows.isEmpty) const ListTile(title: Text('尚無集合。分享第一筆時會建立。')),
            for (final row in rows)
              Card(
                child: Column(
                  children: [
                    ListTile(
                      title: Text(
                        '${row["attached"] == true ? "目前連結" : "已解除連結"} · ${row["count"]} 筆',
                      ),
                      subtitle: Text(
                        '集合：${row["collectionId"]}\n原配對：${row["lastDeviceId"]}',
                      ),
                    ),
                    Wrap(
                      children: [
                        for (final action in [
                          if (row['attached'] == true)
                            'unlink'
                          else ...[
                            if (!paired) 'link',
                            'erase',
                          ],
                        ])
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => _change(action, row),
                            child: Text(_labels[action]!),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    ),
  );
}
