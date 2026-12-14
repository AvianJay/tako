import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_controller.dart';
import '../../core/den/codeaw.dart';
import '../../core/den/codeaw_phone.dart';
import '../../core/den/den_client.dart';
import '../../core/util/json.dart';
import '../../platform/app_services.dart';

class RequestReviewButton extends StatelessWidget {
  const RequestReviewButton({
    super.key,
    required this.api,
    required this.device,
    required this.grantId,
    this.mobileExpiry,
  });
  final DenClient api;
  final CodeawDevice device;
  final String grantId;
  final int? mobileExpiry;
  @override
  Widget build(BuildContext context) => FilledButton.tonalIcon(
    icon: Icon(
      mobileExpiry == null ? Icons.extension_outlined : Icons.phone_android,
    ),
    label: Text(mobileExpiry == null ? '檢查連接器請求' : '手機請求與回覆'),
    onPressed: () => Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => Consumer(
          builder: (context, ref, child) {
            final app = ref.watch(appControllerProvider);
            if (!identical(app.den.codeaw, api)) {
              return const Scaffold(body: Center(child: Text('授權已變更。')));
            }
            return RequestReviewScreen(
              api: api,
              device: device,
              grantId: grantId,
              mobileExpiry: mobileExpiry,
              phone: mobileExpiry == null
                  ? null
                  : CodeawPhone(
                      tools: () => app.toolRegistry,
                      policy: () => app.permissionGate.policy,
                      audit: app.audit,
                      automation: app.services.automation,
                      names: () => app.services.shortcuts.names,
                      available: () =>
                          identical(app.den.codeaw, api) &&
                          app.toolSettings.enabled &&
                          WidgetsBinding.instance.lifecycleState ==
                              AppLifecycleState.resumed,
                    ),
            );
          },
        ),
      ),
    ),
  );
}

class RequestReviewScreen extends StatefulWidget {
  const RequestReviewScreen({
    super.key,
    required this.api,
    required this.device,
    required this.grantId,
    this.mobileExpiry,
    this.phone,
  });
  final DenClient api;
  final CodeawDevice device;
  final String grantId;
  final int? mobileExpiry;
  final CodeawPhone? phone;
  @override
  State<RequestReviewScreen> createState() => _ReviewState();
}

class _ReviewState extends State<RequestReviewScreen> {
  late final AppLifecycleListener _lifecycle;
  final _key = TextEditingController();
  CodeawReview? _client;
  List<CapabilityRequest> _items = [];
  Timer? _timer;
  String? _message;
  bool _foreground = true, _refreshing = false, _deciding = false;
  int _refreshToken = 0;
  bool get _mobile => widget.mobileExpiry != null;
  @override
  void initState() {
    super.initState();
    if (!_mobile) {
      _client = CodeawReview(widget.api, widget.device.id, widget.grantId);
    }
    _lifecycle = AppLifecycleListener(onHide: _hide, onResume: _resume);
    _resume();
  }

  void _hide() {
    _timer?.cancel();
    _foreground = false;
    _refreshToken++;
    _key.clear();
    setState(() => _items = []);
  }

  void _resume() {
    _foreground = true;
    _timer?.cancel();
    _timer = Timer.periodic(
      const Duration(seconds: 6),
      (_) => unawaited(_load()),
    );
    unawaited(_load());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _timer?.cancel();
    _key.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final api = _client;
    if (!mounted || !_foreground || api == null || _deciding || _refreshing) {
      return;
    }
    _refreshing = true;
    final token = _refreshToken;
    try {
      if (_mobile) {
        final phone = widget.phone!;
        await api.advertise(
          phone.actions,
          phone.shortcuts,
          widget.mobileExpiry!,
        );
      }
      final rows = await api.list();
      if (mounted && token == _refreshToken) setState(() => _items = rows);
    } on Object catch (e) {
      if (mounted && token == _refreshToken) {
        setState(() {
          _items = [];
          _message =
              e is DenException && const {401, 403, 404}.contains(e.status)
              ? '裝置授權已失效，請回上一頁檢查。'
              : '無法驗證資料，請核對金鑰、授權與連線。未知結果不要重送。';
        });
      }
    } finally {
      _refreshing = false;
    }
  }

  void _unlock() {
    try {
      final session = CodeawReview(
        widget.api,
        widget.device.id,
        widget.grantId,
        mobileKey: _key.text.trim(),
      );
      _key.clear();
      setState(() {
        _client = session;
        _message = null;
      });
      unawaited(_load());
    } on Object {
      setState(() => _message = '私人裝置金鑰格式錯誤。');
    }
  }

  Future<String?> _file() async {
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['txt', 'md'],
    );
    if (files.isEmpty) return null;
    final file = files.single;
    if (!RegExp(r'\.(txt|md)$', caseSensitive: false).hasMatch(file.name) ||
        (await file.length() ?? 0) > 4096) {
      throw const FormatException('Text only');
    }
    final buffer = <int>[];
    await for (final chunk in file.readAsByteStream()) {
      if (buffer.length + chunk.length > 4096) {
        throw const FormatException('Too large');
      }
      buffer.addAll(chunk);
    }
    final text = utf8.decode(buffer);
    if (text.trim().isEmpty ||
        RegExp(
          r'[\x00-\x08\x0b\x0c\x0e-\x1f\u202a-\u202e\u2066-\u2069]',
        ).hasMatch(text) ||
        utf8.encode(jsonEncode(text)).length > 10000) {
      throw const FormatException('Invalid text');
    }
    return text;
  }

  // Do not let invisible bidirectional controls change the apparent
  // order of argument names or values being reviewed.
  static String _visible(String value) => value.replaceAllMapped(
    RegExp(r'[\u202a-\u202e\u2066-\u2069]'),
    (match) => r'\u' + match[0]!.codeUnitAt(0).toRadixString(16),
  );

  Future<JsonMap?> _confirm(CapabilityRequest item) async {
    final kind = item.kind;
    final file = kind == 'attachment' ? await _file() : null;
    if (!mounted ||
        !_foreground ||
        item.expired ||
        kind == 'attachment' && file == null) {
      return null;
    }
    var text = '';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(kind == 'connector' ? '執行這次連接器請求？' : '只同意這一次？'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('來源：${widget.device.name} · ${item.key.substring(0, 8)}'),
              Text(
                '期限：${DateTime.fromMillisecondsSinceEpoch(item.expiresAt).toLocal()}',
              ),
              const Divider(),
              if (kind == 'connector') ...[
                Text('送至：${item.data['origin']}'),
                Text('${item.data['name']} ／ ${item.data['tool']}'),
                SelectableText(
                  _visible(
                    const JsonEncoder.withIndent(
                      '  ',
                    ).convert(item.data['arguments']),
                  ),
                ),
                const Text('這是外部操作。工具的唯讀標記不是保證；Den 和連接器可看見參數與回覆，結果會傳回電腦。'),
              ] else ...[
                Text(_labels[kind]!),
                SelectableText(item.prompt),
                if (kind == 'notify') const Text('文字可能顯示在鎖定畫面。'),
                if (kind == 'shortcut')
                  const Text('捷徑可能造成外部變更。只會回報呼叫狀態，不傳輸輸出。'),
                if (kind == 'question')
                  TextField(
                    maxLines: 3,
                    maxLength: 1024,
                    onChanged: (v) => text = v.trim(),
                    decoration: const InputDecoration(labelText: '回覆給這台電腦'),
                  ),
                if (file != null) ...[
                  const Text('只傳送以下內容，不傳路徑或檔名。'),
                  SelectableText(file),
                ],
                if (kind == 'question' || kind == 'attachment')
                  const Text('內容會交給電腦的助理和模型，不要提供密碼或金鑰。'),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('拒絕'),
          ),
          FilledButton(
            onPressed: () {
              if (kind != 'question' || text.isNotEmpty) {
                Navigator.pop(ctx, true);
              }
            },
            child: const Text('僅此一次'),
          ),
        ],
      ),
    );
    if (!mounted || !_foreground || accepted != true || item.expired) {
      return null;
    }
    return {if (kind == 'question') 'answer': text, 'text': ?file};
  }

  static const _labels = {
    'connector': '連接器操作',
    'notify': '顯示系統通知',
    'question': '回答問題',
    'attachment': '選擇一份文字檔',
    'shortcut': '執行核准清單中的捷徑',
  };
  Future<void> _act(CapabilityRequest item, bool allow) async {
    if (_deciding || !_foreground || item.expired) return;
    ++_refreshToken;
    setState(() {
      _deciding = true;
      _message = null;
    });
    var status = 'unknown';
    try {
      if (!allow) {
        status = await item.decide(false);
      } else if (item.kind == 'connector') {
        final yes = await _confirm(item);
        if (!mounted || !_foreground) return;
        status = await item.decide(yes != null);
      } else {
        status = await widget.phone!.perform(item, () => _confirm(item));
      }
    } on FormatException {
      status = 'invalid';
    } on Object {
      status = 'unknown';
    } finally {
      if (mounted) {
        setState(() {
          _deciding = false;
          _items = [];
          _message =
              const {
                'returned': '已回傳結果。',
                'declined': '已拒絕。',
                'invalid': '授權或檔案不符。僅限 4 KiB 內 UTF-8 .txt 或 .md。',
              }[status] ??
              '結果未確認，請勿重複操作。';
        });
        unawaited(_load());
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.device.name),
      actions: [
        IconButton(
          onPressed: _load,
          icon: const Icon(Icons.refresh),
          tooltip: '重新整理',
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_deciding) const Text('確認中，請勿重送。'),
        if (_message != null) Text(_message!),
        if (_mobile && _client == null) ...[
          const Text(
            '輸入這台電腦授權時顯示的私人裝置金鑰。只在本畫面使用，不會傳給 Den。開啟後會將支援的功能與核准捷徑名稱加密傳給電腦。',
          ),
          TextField(
            key: const ValueKey('mobile-key'),
            controller: _key,
            obscureText: true,
            maxLength: 43,
            enableSuggestions: false,
            autocorrect: false,
          ),
          FilledButton(onPressed: _unlock, child: const Text('開啟手機請求')),
        ] else ...[
          Text(
            _mobile
                ? '保持此頁在前景以接收請求。需要逐項同意，離開後不會自動執行。'
                : '逐筆檢查工具、目的地與參數。一般聊天及既有權限不能代為核准。',
          ),
          if (_mobile) ...[
            Text(
              '目前可用：${widget.phone!.actions.map((k) => _labels[k]).join('、')}',
            ),
            TextButton(
              onPressed: _deciding
                  ? null
                  : () => setState(() {
                      _refreshToken++;
                      _client = null;
                      _items = [];
                    }),
              child: const Text('清除金鑰並離開接收模式'),
            ),
          ],
          if (_items.isEmpty) const ListTile(title: Text('沒有待確認的請求')),
          for (final item in _items)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _labels[item.kind]!,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    Text(
                      item.kind == 'connector'
                          ? '${item.data['name']} ／ ${item.data['tool']}'
                          : item.prompt,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Wrap(
                      spacing: 12,
                      children: [
                        TextButton(
                          onPressed: _deciding ? null : () => _act(item, false),
                          child: const Text('拒絕'),
                        ),
                        FilledButton.tonal(
                          onPressed: _deciding ? null : () => _act(item, true),
                          child: Text(
                            item.kind == 'attachment' ? '選擇並預覽' : '查看詳情',
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      ],
    ),
  );
}
