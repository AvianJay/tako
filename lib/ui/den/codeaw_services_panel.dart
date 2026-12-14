import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/den/codeaw.dart';
import '../../core/den/den_client.dart';
import '../../core/util/json.dart';
import 'codeaw_artifacts_screen.dart';
import 'codeaw_delegation_screen.dart';
import 'codeaw_memory_button.dart';
import 'codeaw_requests_screen.dart';
import 'codeaw_tasks_screen.dart';

class CodeawServicesPanel extends StatefulWidget {
  const CodeawServicesPanel({
    super.key,
    required this.api,
    required this.device,
  });
  final DenClient api;
  final CodeawDevice device;
  @override
  State<CodeawServicesPanel> createState() => _ServicesState();
}

class _ServicesState extends State<CodeawServicesPanel> {
  static const _names = {
    'commands:execute': '遠端文字工作',
    'agents:delegate': '助理雙向委派',
    'artifacts:share': '指定檔案分享',
    'memory:sync': '選擇性記憶與偏好',
    'gateway:models': 'Den 模型閘道',
    'connectors:invoke': 'Den 連接器',
    'mobile:request': '手機能力請求',
  };
  static final scopes = _names.keys.toSet();
  Set<String> _available = {};
  Map<String, String> _grants = {};
  int? _commandExpiry;
  int? _delegationExpiry;
  int? _mobileExpiry;
  int _generation = 0;
  bool _busy = false;
  bool _failed = false;
  CodeawPair? _code;
  String? _scope;
  Timer? _expire;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void didUpdateWidget(CodeawServicesPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.device.id != widget.device.id) {
      _grants = {};
      _available = {};
      _code = null;
    }
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _expire?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final generation = ++_generation;
    try {
      final reply = await widget.api.codeawServices(widget.device.id);
      if (!mounted || generation != _generation) return;
      final available = asList(
        reply['available'],
      )!.whereType<String>().toSet().intersection(scopes);
      final grants = <String, String>{};
      final now = DateTime.now().millisecondsSinceEpoch;
      var next = now + 86400000;
      for (final entry in asList(reply['services'])!) {
        final data = asMap(entry)!;
        final expires = data['expiresAt'] as int;
        if (!scopes.contains(data['scope']) || expires <= now) continue;
        if (expires < next) next = expires;
        if (data['scope'] == 'agents:delegate') _delegationExpiry = expires;
        if (data['scope'] == 'commands:execute') _commandExpiry = expires;
        if (data['scope'] == 'mobile:request') _mobileExpiry = expires;
        grants[data['scope'] as String] = codeawDeviceId(data['grantId']);
      }
      _expire?.cancel();
      if (_code != null && _code!.expiresAt.millisecondsSinceEpoch < next) {
        next = _code!.expiresAt.millisecondsSinceEpoch;
      }
      if (next > now) {
        _expire = Timer(Duration(milliseconds: next - now), () {
          if (!mounted) return;
          setState(() {
            _code = null;
            _grants = {};
          });
          unawaited(_refresh());
        });
      }
      setState(() {
        _grants = grants;
        _available = available;
        if (grants.containsKey(_scope) ||
            _code?.expiresAt.isAfter(DateTime.now()) == false) {
          _code = null;
        }
      });
    } on Object {
      if (mounted && generation == _generation) {
        setState(() {
          _grants = {};
          _available = {};
          _code = null;
        });
      }
    }
  }

  Future<void> _change(String scope) async {
    final id = widget.device.id;
    final api = widget.api;
    final grant = _grants[scope];
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(grant != null ? '撤銷此權限？' : '另外授權 24 小時？'),
        content: Text(
          grant != null
              ? '這不會回收已下載的內容，也不代表執行中的工作已停止。'
              : switch (scope) {
                  'agents:delegate' =>
                    '允許配對裝置互提文字工作或問題。需獨立金鑰，發起端逐次授權、接收端逐筆核准。模型可能計費。Den 保留加密請求與回執至撤銷或到期，並可見配對、時間及狀態。不含終端機、檔案及其他工具。',
                  'commands:execute' =>
                    '允許在這部電腦要求文字工作、檢視結果與處理該工作的請求。電腦的模型可能計費。這不授予檔案或終端機存取權。',
                  'memory:sync' =>
                    '只有手動分享的項目。Den 可讀取並長期保留；同一配對重新授權會恢復讀取。只有原 Tako 裝置能管理，登出前請先處理。',
                  'gateway:models' =>
                    '允許電腦查詢和使用你在 Den 可存取的聊天模型，可能產生費用。Den 和模型供應商能讀取聊天內容。僅限模型閘道，不含帳號或連接器。',
                  'connectors:invoke' =>
                    '讓電腦探索已啟用的連接器並要求逐次操作。Den 管理者可見請求與結果，手機確認後才會送至連接器。',
                  'mobile:request' =>
                    '允許這台電腦向手機提出請求。手機需開啟頁面，逐次檢查並同意才能操作。內容使用另外一把裝置金鑰加密。',
                  _ => '只允許取回電腦另行選擇分享的檔案。這不會自動上傳任何內容。',
                },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(grant != null ? '撤銷' : '取得一次性代碼'),
          ),
        ],
      ),
    );
    if (accepted != true ||
        !mounted ||
        _busy ||
        api != widget.api ||
        id != widget.device.id) {
      return;
    }
    setState(() {
      _busy = true;
      _failed = false;
      _code = null;
    });
    try {
      if (grant == null) {
        final value = await api.codeawServiceCode(id, scope);
        if (mounted && api == widget.api && id == widget.device.id) {
          setState(() {
            _scope = scope;
            _code = value;
          });
        }
      } else {
        await api.revokeCodeawService(id, grant);
      }
      if (mounted) await _refresh();
    } on Object {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = _grants.keys.toSet().intersection(_available);
    final api = widget.api,
        device = widget.device,
        grant = _grants['commands:execute'],
        expiry = _commandExpiry;
    if (_available.isEmpty && _grants.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final scope in scopes)
          if (_available.contains(scope) || _grants.containsKey(scope))
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_names[scope]!),
              subtitle: Text(active.contains(scope) ? '已另外授權' : '未啟用'),
              trailing: TextButton(
                onPressed: _busy ? null : () => _change(scope),
                child: Text(_grants.containsKey(scope) ? '撤銷' : '授權'),
              ),
            ),
        if (_failed) const Text('無法確認變更，請重新整理。'),
        if (_code case final code?) ...[
          const Text('請在配對電腦執行下列指令，再輸入代碼。代碼五分鐘內有效。'),
          SelectableText('codeaw-bridge den authorize $_scope'),
          SelectableText(
            code.code,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          TextButton(onPressed: _refresh, child: const Text('檢查授權')),
        ],
        for (final scope in ['connectors:invoke', 'mobile:request'])
          if (active.contains(scope))
            RequestReviewButton(
              api: api,
              device: device,
              grantId: _grants[scope]!,
              mobileExpiry: scope == 'mobile:request' ? _mobileExpiry : null,
            ),
        if (active.contains('agents:delegate') && _delegationExpiry != null)
          CodeawDelegationButton(
            api: api,
            device: device,
            grantId: _grants['agents:delegate']!,
            expiresAt: _delegationExpiry!,
          ),
        if (active.contains('commands:execute') &&
            grant != null &&
            expiry != null)
          FilledButton.tonalIcon(
            key: const ValueKey('connected-tasks'),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => CodeawTasksScreen(
                  api: api,
                  device: device,
                  grantId: grant,
                  expiresAt: expiry,
                ),
              ),
            ),
            icon: const Icon(Icons.task_outlined),
            label: const Text('派工與待辦'),
          ),
        if (active.contains('artifacts:share') && widget.device.shareRuns) ...[
          Text('收件授權：${_grants["artifacts:share"]}'),
          CodeawArtifactsButton(api: widget.api, device: widget.device),
        ],
        if (active.contains('memory:sync'))
          CodeawMemoryButton(
            api: widget.api,
            device: widget.device,
            grantId: _grants['memory:sync']!,
          ),
      ],
    );
  }
}
