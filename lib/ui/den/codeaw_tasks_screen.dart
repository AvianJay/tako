import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../core/den/codeaw.dart';
import '../../core/den/codeaw_commands.dart';
import '../../core/den/codeaw_receipts.dart';
import '../../core/den/den_client.dart';
import '../../core/util/json.dart';

/// Message contents are rendered as plain text, never parsed as URLs or
/// approvals. Only explicit buttons on a specific authenticated operation
/// may send a response, and the PC rechecks it before performing work.
class CodeawTasksScreen extends StatefulWidget {
  const CodeawTasksScreen({
    super.key,
    required this.api,
    required this.device,
    required this.grantId,
    required this.expiresAt,
  });
  final DenClient api;
  final CodeawDevice device;
  final String grantId;
  final int expiresAt;
  @override
  State<CodeawTasksScreen> createState() => _TasksState();
}

class _TasksState extends State<CodeawTasksScreen> {
  final _secret = TextEditingController();
  final _message = TextEditingController();
  static const _vault = CodeawReceipts.vault;
  late final AppLifecycleListener _lifecycle;
  String? _storageKey;
  CodeawTasks? _tasks;
  List<JsonMap> _items = [];
  int _epoch = 0;
  bool _ready = false,
      _busy = false,
      _loading = false,
      _personal = false,
      _visible = false;
  String? _executor;
  int _minutes = 5;
  String? _error;
  CodeawReceipts? _journal;
  CodeawReceipt? _uncertain;
  int? _observedAt;
  bool _retryUnlock = false;
  bool get _blocked => _busy || _journal == null || _uncertain != null;
  bool _mayRelease(CodeawReceipt receipt) =>
      _tasks != null &&
      (receipt.grantId != widget.grantId ||
          (_observedAt != null && _observedAt! >= receipt.expiresAt));
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onHide: _hide, onResume: _resume);
    _resume();
  }

  @override
  void didUpdateWidget(CodeawTasksScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.device.id != widget.device.id ||
        oldWidget.grantId != widget.grantId) {
      final active = _visible;
      _hide();
      if (active) _resume();
    }
  }

  void _resume() {
    if (_visible) {
      if (_ready && !_busy) unawaited(_refresh());
      return;
    }
    _visible = true;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_visible || _busy || _loading || !_ready) return;
      if (_retryUnlock && _journal == null) {
        unawaited(_restore());
      } else if (_tasks != null || _retryUnlock) {
        unawaited(_refresh());
      }
    });
    unawaited(_restore());
  }

  void _hide() {
    _timer?.cancel();
    ++_epoch;
    _visible = false;
    _secret.clear();
    _message.clear();
    setState(() {
      _tasks = null;
      _error = null;
      _storageKey = null;
      _journal = null;
      _uncertain = null;
      _observedAt = null;
      _retryUnlock = false;
      _executor = null;
      _items = [];
      _ready = false;
      _loading = false;
      _busy = false;
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle.dispose();
    _secret.dispose();
    _message.dispose();
    super.dispose();
  }

  Future<void> _restore() async {
    final epoch = ++_epoch;
    _retryUnlock = false;
    _ready = false;
    String? key;
    try {
      final journal = await CodeawReceipts.open(widget.api);
      final storageKey = await CodeawReceipts.secretKey(
        widget.api,
        widget.device.id,
        widget.grantId,
      );
      final receipt = await journal.pending(widget.device.id);
      key = await _vault.read(key: storageKey);
      if (!mounted || epoch != _epoch) return;
      _storageKey = storageKey;
      _journal = journal;
      _uncertain = receipt;
    } on Object {
      if (!mounted || epoch != _epoch) return;
      _storageKey = null;
      _journal = null; // no unprotected fallback
      _retryUnlock = true;
    }
    if (!mounted || epoch != _epoch) return;
    if (key != null) await _unlock(key);
    if (mounted && epoch == _epoch) setState(() => _ready = true);
  }

  Future<void> _unlock(String key) async {
    if (_busy) return;
    final epoch = _epoch;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final api = CodeawTasks(
        widget.api,
        widget.device.id,
        widget.grantId,
        key,
      );
      final value = await api.list();
      if (!mounted || epoch != _epoch) return;
      final receipt = await _journal?.inspect(api, value);
      if (!mounted || epoch != _epoch) return;
      _secret.clear();
      setState(() {
        _tasks = api;
        _uncertain = receipt;
        _observedAt = value.observedAt;
        _items = value.items;
        _personal = value.personal;
        if (!_personal) _executor = null;
      });
      if (_storageKey != null) {
        try {
          await _vault.write(key: _storageKey!, value: key);
        } on Object {
          /* in memory only */
        }
      }
    } on Object catch (e) {
      if (mounted && epoch == _epoch) {
        _retryUnlock =
            _journal == null ||
            e is DenException && (e.status == null || e.status! >= 500);
        setState(
          () => _error = e is DenException && e.code == 'waiting_for_bridge'
              ? '請等待電腦第一次連線。'
              : '無法驗證，請核對電腦金鑰、網路與授權。',
        );
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  Future<void> _refresh() async {
    final api = _tasks;
    if (api == null || _journal == null) {
      if (_visible && !_busy && _ready) await _restore();
      return;
    }
    if (_loading || !_visible) return;
    final epoch = _epoch;
    _loading = true;
    try {
      final value = await api.list();
      if (!mounted || epoch != _epoch) return;
      final receipt = await _journal?.inspect(api, value);
      if (!mounted || epoch != _epoch) return;
      final changed = value.items
          .where(
            (item) =>
                _items.any(
                  (old) =>
                      old['key'] == item['key'] &&
                      old['state'] != item['state'],
                ) &&
                const {
                  'completed',
                  'failed',
                  'interrupted',
                  'waiting',
                  'cancelled',
                }.contains(item['state']),
          )
          .firstOrNull;
      setState(() {
        _items = value.items;
        _personal = value.personal;
        if (!_personal) _executor = null;
        _uncertain = receipt;
        _observedAt = value.observedAt;
        _error = null;
      });
      if (changed != null &&
          mounted &&
          ModalRoute.of(context)?.isCurrent == true) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_label(changed))));
      }
    } on Object catch (e) {
      if (!mounted || epoch != _epoch) return;
      final denied =
          DateTime.now().millisecondsSinceEpoch >= widget.expiresAt ||
          e is DenException && const {401, 403, 404}.contains(e.status);
      setState(() {
        _items = [];
        _personal = false;
        _error = denied ? '已撤銷或逾期，請回上頁確認。' : '無法更新，執行結果未知。請勿重複派工。';
        if (denied) _tasks = null;
      });
      if (denied && _storageKey != null) {
        try {
          await _vault.delete(key: _storageKey!);
        } on Object {
          /* already inaccessible */
        }
      }
    } finally {
      if (epoch == _epoch) _loading = false;
    }
  }

  Future<void> _send(
    String kind, {
    JsonMap? task,
    JsonMap? content,
    int? deadline,
  }) async {
    final api = _tasks;
    final journal = _journal;
    if (api == null || journal == null || _blocked || !_visible) return;
    if (kind == 'create' && (_executor != 'personal' || !_personal)) return;
    final key = CodeawTasks.newKey();
    final epoch = _epoch;
    final expiry = min(
      widget.expiresAt,
      min(
        deadline ?? widget.expiresAt,
        DateTime.now().millisecondsSinceEpoch +
            (task == null || kind == 'followup' ? _minutes * 60000 : 60000),
      ),
    );
    setState(() {
      _busy = true;
      _error = null;
    });
    var submitted = false;
    try {
      final envelope = await api.prepare(
        key: key,
        kind: kind,
        resource: task?['runId'] as String? ?? _executor!,
        expectedRevision: task?['revision'] as int? ?? 0,
        expiresAt: expiry,
        content: content ?? {},
      );
      if (!mounted || epoch != _epoch) return;
      final receipt = CodeawReceipt(api.deviceId, envelope);
      await journal.reserve(receipt);
      if (!mounted ||
          epoch != _epoch ||
          expiry <= DateTime.now().millisecondsSinceEpoch) {
        // Not a single network byte was issued. This was a local preparation only.
        await journal.resolve(receipt);
        if (mounted && epoch == _epoch) setState(() => _error = '已逾期，未送出。');
        return;
      }
      setState(() => _uncertain = receipt);
      if (kind == 'create') _message.clear();
      submitted = true;
      await api.submit(envelope);
      // A fully validated acknowledgement can settle the record even if the
      // screen disappeared. Never clear on HTTP status alone.
      await journal.resolve(receipt);
      if (!mounted || epoch != _epoch) return;
      setState(() => _uncertain = null);
      await _refresh();
    } on Object {
      if (!mounted || epoch != _epoch) return;
      if (submitted) {
        await _refresh();
      } else {
        CodeawReceipt? existing;
        try {
          existing = await journal.pending(api.deviceId);
        } on Object {
          // A damaged or inaccessible journal cannot authorize another POST.
          if (mounted && epoch == _epoch) _journal = null;
        }
        if (!mounted || epoch != _epoch) return;
        setState(() {
          _uncertain = existing;
          _error = existing == null ? '無法安全儲存派工收據，未送出。' : null;
        });
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  Future<void> _release(CodeawReceipt receipt) async {
    final epoch = _epoch;
    final journal = _journal;
    if (_busy || journal == null || !_mayRelease(receipt)) return;
    final checked = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('已在電腦核對這筆工作？'),
        content: SelectableText(
          '${widget.device.name}\n${receipt.key}\n'
          '解除只移除本機派工鎖，不會取消或重送。沒有收據不代表工作沒執行，請先在電腦確認，避免重複計費。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('保留'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('已核對，解除'),
          ),
        ],
      ),
    );
    if (!mounted ||
        epoch != _epoch ||
        checked != true ||
        _busy ||
        _uncertain?.key != receipt.key ||
        !_mayRelease(receipt)) {
      return;
    }
    setState(() => _busy = true);
    try {
      await journal.resolve(receipt);
      if (mounted && epoch == _epoch) {
        _message.clear();
        await _refresh();
      }
    } on Object {
      if (mounted && epoch == _epoch) setState(() => _error = '未能解除派工鎖。');
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  Future<void> _withdraw(String key) async {
    if (_busy) return;
    final epoch = _epoch;
    setState(() => _busy = true);
    try {
      await _tasks!.withdraw(key);
      if (mounted && epoch == _epoch) await _refresh();
    } on Object {
      if (mounted && epoch == _epoch) {
        setState(() => _error = '未確認撤回，電腦可能已接收工作。');
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  Future<void> _respond(JsonMap task, {JsonMap? question}) async {
    final permission = question?['kind'] == 'permission';
    final followup = question == null;
    final epoch = _epoch;
    String answer = '';
    final reply = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          followup
              ? '接續工作'
              : permission
              ? '批准這一次讀取？'
              : '回覆電腦上的助理',
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (followup)
                const Text('只帶入上一筆回覆，會另建有連結的工作。')
              else ...[
                Text(permission ? '讀取電腦當地時間與時區' : '${question['prompt']}'),
                Text('送至：${question['destination']}'),
                const Text('不要提供密碼或金鑰。'),
              ],
              if (!permission)
                TextField(
                  onChanged: (v) => answer = v.trim(),
                  maxLength: 1024,
                  maxLines: 3,
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('返回'),
          ),
          if (!followup)
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'reject'),
              child: const Text('拒絕'),
            ),
          FilledButton(
            onPressed: () {
              if (permission || answer.isNotEmpty) {
                Navigator.pop(ctx, permission ? 'allow' : 'answer');
              }
            },
            child: Text(permission ? '僅此一次' : '送出'),
          ),
        ],
      ),
    );
    if (!mounted || epoch != _epoch || reply == null) return;
    if (question == null) {
      await _send('followup', task: task, content: {'prompt': answer});
      return;
    }
    await _send(
      permission ? 'approve' : 'answer',
      task: task,
      deadline: question['expiresAt'] as int,
      content: {
        for (final k in [
          'operationId',
          'requestId',
          'digest',
          'revision',
          'expiresAt',
        ])
          k: question[k],
        'choice': reply,
        if (reply == 'answer') 'answer': answer,
      },
    );
  }

  String _uncertainLabel(CodeawReceipt receipt) {
    if (receipt.grantId != widget.grantId) return '授權已變更';
    return _mayRelease(receipt) ? '投遞期限已過' : '尚未確認送達';
  }

  String _label(JsonMap row) {
    final state = asString(row['state']);
    if (state != null) {
      return const {
            'completed': '完成',
            'cancelled': '已確認停止',
            'interrupted': '執行結果未知，請核對',
            'failed': '執行失敗',
            'cancelling': '已要求停止，待電腦確認',
            'waiting': '需要你的回應',
            'queued': '電腦已接收',
            'running': '執行中',
          }[state] ??
          '狀態未知';
    }
    final delivery = asString(row['delivery']);
    if (delivery == 'expired' && row['deliveryRevision'] != 2) {
      return '投遞逾時，執行結果未知';
    }
    if (delivery == 'accepted' && row['kind'] == 'cancel') {
      return '已要求停止，請看工作狀態';
    }
    return const {
          'pending': '已排隊，尚未送達電腦',
          'accepted': '已接收，待同步',
          'rejected': '電腦拒絕',
          'withdrawn': '已撤回',
          'expired': '未送達，已逾期',
          'revoked': '已撤銷，執行結果未知',
          'delivered': '已投遞，待確認',
        }[delivery] ??
        '尚未確認';
  }

  Widget _tile(JsonMap row) {
    final view = asMap(row['view']);
    final question = asMap(view?['question']);
    final state = row['state'];
    final id = asString(row['runId']) ?? row['key'] as String;
    final kind =
        const {
          'create': '工作',
          'followup': '接續',
          'answer': '回覆',
          'approve': '決策',
          'cancel': '停止要求',
        }[row['kind']] ??
        '工作';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$kind · ${id.substring(0, 8)} · ${_label(row)}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (view?['text'] case final String text) ...[
              SelectableText(text),
              if (view?['truncated'] == true) const Text('已達回傳長度上限。'),
            ],
            if (row['delivery'] == 'pending') ...[
              Text(
                '投遞期限：${DateTime.fromMillisecondsSinceEpoch(row['expiresAt'] as int).toLocal()}',
              ),
              TextButton(
                onPressed: _busy ? null : () => _withdraw(row['key'] as String),
                child: const Text('撤回尚未投遞的要求'),
              ),
            ],
            if (question != null)
              FilledButton.tonal(
                onPressed: _blocked
                    ? null
                    : () => _respond(row, question: question),
                child: Text(
                  question['kind'] == 'permission' ? '檢查工具請求' : '查看問題',
                ),
              ),
            if (const {'running', 'waiting', 'queued'}.contains(state))
              TextButton(
                onPressed: _blocked ? null : () => _send('cancel', task: row),
                child: const Text('要求停止'),
              ),
            if (state == 'completed')
              TextButton(
                onPressed: _blocked ? null : () => _respond(row),
                child: const Text('接續工作'),
              ),
            if (row['runId'] != null)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('詳細資訊'),
                children: [
                  SelectableText(
                    '執行位置：${widget.device.name}\n工作：$id\n版本 ${row['revision']} · ${row['delivery']}',
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final actions = _items.where((i) => asMap(i['view'])?['question'] != null);
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.device.name),
        actions: [
          IconButton(
            tooltip: '重新整理',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (!_ready || _busy) const LinearProgressIndicator(),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_ready && _journal == null)
            const Text('安全儲存區無法使用，派工已停用。請解鎖裝置後重新整理。'),
          if (_uncertain case final receipt?) ...[
            Text(
              '${receipt.key.substring(0, 8)} · ${_uncertainLabel(receipt)}，執行結果未知。自動核對中，不會重送。',
            ),
            if (_mayRelease(receipt))
              TextButton(
                onPressed: _busy ? null : () => _release(receipt),
                child: const Text('核對後解除派工鎖'),
              ),
          ],
          if (_ready && _tasks == null) ...[
            const Text('首次使用請輸入電腦授權時顯示的私人工作金鑰。只在這台裝置解密，不會傳給 Den。'),
            TextField(
              key: const ValueKey('task-key'),
              controller: _secret,
              autocorrect: false,
              enableSuggestions: false,
              obscureText: true,
              maxLength: 43,
            ),
            FilledButton(
              onPressed: _busy ? null : () => _unlock(_secret.text.trim()),
              child: const Text('驗證金鑰'),
            ),
          ] else if (_tasks != null) ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('執行位置'),
              subtitle: Text(widget.device.name),
              leading: const Icon(Icons.computer_outlined),
              trailing: TextButton(
                onPressed: _busy ? null : () => Navigator.maybePop(context),
                child: const Text('更換電腦'),
              ),
            ),
            DropdownButtonFormField<String>(
              key: ValueKey('executor-$_personal'),
              isExpanded: true,
              initialValue: _executor,
              decoration: const InputDecoration(labelText: '執行者'),
              items: [
                if (_personal)
                  const DropdownMenuItem(
                    value: 'personal',
                    child: Text('Personal Agent · 文字模式'),
                  ),
                for (final agent in widget.device.agents.where(
                  (a) => a != 'personal',
                ))
                  DropdownMenuItem(
                    value: agent,
                    enabled: false,
                    child: Text('$agent · 僅可查看'),
                  ),
              ],
              onChanged: _personal && !_busy
                  ? (value) => setState(() => _executor = value)
                  : null,
            ),
            if (!_personal) const Text('電腦未啟用文字執行，請確認夥伴設定。'),
            const Text('僅限文字。交給電腦設定的模型處理，可能計費。電腦離線時會排隊，逾期不再投遞。'),
            TextField(
              key: const ValueKey('task-prompt'),
              controller: _message,
              minLines: 2,
              maxLines: 5,
              maxLength: 4096,
              decoration: const InputDecoration(labelText: '請電腦處理…'),
            ),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 12,
              children: [
                DropdownButton<int>(
                  value: _minutes,
                  items: [
                    for (final m in [1, 5, 9])
                      DropdownMenuItem(value: m, child: Text('$m 分鐘內接收')),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _minutes = value!),
                ),
                FilledButton(
                  onPressed: !_personal || _executor == null || _blocked
                      ? null
                      : () {
                          if (_message.text.trim().isNotEmpty) {
                            unawaited(
                              _send(
                                'create',
                                content: {'prompt': _message.text.trim()},
                              ),
                            );
                          }
                        },
                  child: const Text('派工'),
                ),
              ],
            ),
            if (actions.isNotEmpty) ...[
              const Divider(),
              const Text('待辦'),
              for (final item in actions) _tile(item),
            ],
            const Divider(),
            const Text('最近工作與操作'),
            for (final item in _items.where((i) => !actions.contains(i)))
              _tile(item),
          ],
        ],
      ),
    );
  }
}
