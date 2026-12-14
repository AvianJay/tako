import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_controller.dart';
import '../../core/den/codeaw.dart';
import '../../core/den/codeaw_receipts.dart';
import '../../core/den/delegation_agent.dart';
import '../../core/den/den_client.dart';
import '../../core/den/shared_question.dart';
import '../../core/permissions/permission_policy.dart';

class CodeawDelegationButton extends StatelessWidget {
  const CodeawDelegationButton({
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
  Widget build(BuildContext context) => FilledButton.tonalIcon(
    icon: const Icon(Icons.swap_horiz),
    label: const Text('助理互派與回覆'),
    onPressed: () => Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => Consumer(
          builder: (ctx, ref, child) {
            final app = ref.watch(appControllerProvider);
            if (!identical(app.den.codeaw, api)) {
              return const Scaffold(body: Center(child: Text('目前帳號或連線已變更。')));
            }
            final profile = app.selectedProvider;
            String? label;
            if (profile != null &&
                app.toolSettings.enabled &&
                app.toolSettings.maxSteps > 0) {
              try {
                label = connectedTextDestination(profile);
              } on FormatException {
                /* no text target */
              }
            }
            return CodeawDelegationScreen(
              key: ValueKey((device.id, grantId, api)),
              api: api,
              device: device,
              grantId: grantId,
              expiresAt: expiresAt,
              provider: label,
              canAsk: profile?.capabilities.tools == true,
              available: () =>
                  ctx.mounted &&
                  app.appInForeground &&
                  identical(app.den.codeaw, api),
              agent: (session, live) => DelegationAgent(
                api: session,
                provider: profile!,
                adapterFor: app.adapterFor,
                audit: app.audit,
                policy: () {
                  final current = app.permissionGate.policy;
                  return current.copyWith(
                    overrides: {
                      ...current.overrides,
                      for (final name in app.toolSettings.disabled)
                        name: ToolPermission.deny,
                    },
                  );
                },
                live: () {
                  if (!live() ||
                      !ctx.mounted ||
                      !app.appInForeground ||
                      !identical(app.den.codeaw, api) ||
                      app.busy ||
                      !app.toolSettings.enabled ||
                      app.toolSettings.maxSteps < 1) {
                    return false;
                  }
                  final now = app.selectedProvider;
                  return now != null &&
                      now.id == profile.id &&
                      now.model == profile.model &&
                      now.baseUrl == profile.baseUrl &&
                      now.requestApiType == profile.requestApiType &&
                      now.apiKeyRef == profile.apiKeyRef &&
                      now.extraHeadersRef == profile.extraHeadersRef;
                },
              ),
            );
          },
        ),
      ),
    ),
  );
}

class CodeawDelegationScreen extends StatefulWidget {
  const CodeawDelegationScreen({
    super.key,
    required this.api,
    required this.device,
    required this.grantId,
    required this.expiresAt,
    required this.provider,
    required this.canAsk,
    required this.agent,
    required this.available,
  });
  final DenClient api;
  final CodeawDevice device;
  final String grantId;
  final int expiresAt;
  final String? provider;
  final bool canAsk;
  final DelegationAgent Function(CodeawDelegations, bool Function()) agent;
  final bool Function() available;
  @override
  State<CodeawDelegationScreen> createState() => _DelegationState();
}

class _DelegationState extends State<CodeawDelegationScreen> {
  final _secret = TextEditingController(),
      _question = TextEditingController(),
      _response = TextEditingController();
  CodeawDelegations? _session;
  CodeawReceipts? _journal;
  CodeawReceipt? _unconfirmed;
  List<Delegation> _rows = [];
  String? _note, _reply;
  int _epoch = 0;
  bool _busy = false, _refreshing = false, _ready = false, _foreground = true;
  late final AppLifecycleListener _lifecycle;
  late final Timer _timer, _expiry;
  int get _now => DateTime.now().millisecondsSinceEpoch;
  bool get _active =>
      mounted && _foreground && widget.available() && _now < widget.expiresAt;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onHide: () {
        _foreground = false;
        _lock();
      },
      onResume: () {
        _foreground = true;
        if (mounted) setState(() {});
      },
    );
    _timer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_load()),
    );
    _expiry = Timer(Duration(milliseconds: widget.expiresAt - _now), _lock);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _timer.cancel();
    _expiry.cancel();
    _secret.dispose();
    _question.dispose();
    _response.dispose();
    super.dispose();
  }

  void _lock([String? message]) {
    if (!mounted) return;
    _epoch++;
    _secret.clear();
    _response.clear();
    _question.clear();
    setState(() {
      _busy = false;
      _ready = false;
      _refreshing = false;
      _session = null;
      _journal = null;
      _unconfirmed = null;
      _rows = [];
      _reply = null;
      _note = message;
    });
  }

  Future<void> _unlock() async {
    if (_busy || !_active) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final session = CodeawDelegations(
        widget.api,
        widget.device.id,
        widget.grantId,
        _secret.text.trim(),
        widget.expiresAt,
      );
      _secret.clear();
      CodeawReceipts? journal;
      try {
        journal = await CodeawReceipts.open(widget.api, delegation: true);
      } on Object {
        /* no sender until native storage is available */
      }
      if (!_active || _epoch != epoch) return;
      setState(() {
        _session = session;
        _journal = journal;
        _busy = false;
      });
      await _load();
    } on Object {
      if (_active && _epoch == epoch) _lock('請使用這份授權專屬的委派金鑰。');
    }
  }

  Future<void> _load() async {
    final session = _session;
    if (!_active || _refreshing || _busy || session == null) return;
    final epoch = _epoch;
    _refreshing = true;
    try {
      final rows = await session.list();
      final pending = await _journal?.inspectDelegations(session, rows);
      if (!_active || epoch != _epoch || _busy) return;
      final complete = rows
          .where(
            (i) =>
                !i.active && _rows.any((old) => old.sameTask(i) && old.active),
          )
          .firstOrNull;
      if (!_rows.any(
        (r) =>
            r.incoming &&
            r.state == 'pending' &&
            rows.any((i) => i.sameTask(r) && i.state == 'pending'),
      )) {
        _response.clear();
      }
      setState(() {
        _rows = rows;
        _unconfirmed = pending;
        _ready = true;
        if (complete != null) {
          _note = '委派 ${complete.key.substring(0, 8)}：${_status(complete)}';
        }
      });
    } on Object catch (e) {
      if (!_active || epoch != _epoch || _busy) return;
      if (e is DenException && {401, 403, 404}.contains(e.status)) {
        _lock('授權已失效，請返回檢查。');
      } else {
        _response.clear();
        setState(() {
          _ready = false;
          _rows = [];
          _reply = null;
          _note = '無法驗證連線或金鑰。將自動對帳，請勿重送。';
        });
      }
    } finally {
      if (epoch == _epoch) _refreshing = false;
    }
  }

  Future<void> _run(
    Future<String> Function(CodeawDelegations, bool Function()) action,
  ) async {
    final session = _session;
    if (!_active || session == null || _busy || !_ready) return;
    final epoch = ++_epoch;
    bool live() => _active && epoch == _epoch && identical(session, _session);
    setState(() {
      _busy = true;
      _refreshing = false;
      _note = null;
      _reply = null;
    });
    try {
      final text = await action(session, live);
      if (live()) setState(() => _reply = text);
    } on Object {
      if (live()) setState(() => _note = '無法確認結果，請查看下方收據，不會自動重送。');
    } finally {
      if (live()) {
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  Future<bool> _confirm(String message) async =>
      (await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('返回'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('確認'),
            ),
          ],
        ),
      )) ==
      true;

  void _ask([Delegation? selected]) {
    final question = _question.text.trim();
    final journal = _journal;
    final provider = widget.provider;
    if (question.isEmpty || journal == null || provider == null) return;
    _question.clear();
    unawaited(
      _run((session, live) {
        final turn = widget.agent(session, live);
        if (turn.destination != provider) throw const FormatException();
        return turn.ask(
          question: question,
          journal: journal,
          selected: selected,
          authorize: (tool) async =>
              live() &&
              (tool != 'cancel_codeaw' ||
                  selected != null &&
                      await _confirm(
                        '助理想取消指定工作 ${selected.key.substring(0, 8)}，確定嗎？',
                      )),
        );
      }),
    );
  }

  String _status(Delegation i) => switch (i.state) {
    'pending' => '等候接收端核准',
    'running' => '接收端已認領，執行中或等待對帳',
    'cancelling' => '已要求取消，尚未確認',
    'cancelled' => i.revision == 2 ? '接收前已取消' : '已確認取消',
    'declined' => '接收端已拒絕',
    'expired' => '未接收，已逾期',
    'completed' => '已完成',
    _ => '執行結果未知，請勿重試',
  };

  Widget _item(Delegation i) {
    final provider = widget.provider;
    final phone = i.incoming;
    final human = i.kind == 'question';
    final title = phone ? (human ? '電腦想問你' : '電腦請 Tako 回答') : 'Tako → Codeaw';
    return Card(
      key: ValueKey(i.key),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$title · ${_status(i)}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            Text(i.text),
            if (i.answer != null) SelectableText('回覆：${i.answer}'),
            if (phone && i.state == 'pending' && !i.expired) ...[
              if (human) ...[
                const Text('回覆會送回配對電腦。請勿提供密碼或驗證碼。'),
                TextField(
                  controller: _response,
                  maxLength: 1000,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: '只回覆這筆'),
                ),
              ] else if (provider != null)
                Text('僅將此題送至 $provider，可能計費。最多一次、要求 512 tokens，結果會傳回配對電腦。'),
              Wrap(
                children: [
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _run((session, live) async {
                            await session.finish(i, 'declined', live);
                            return '已拒絕。';
                          }),
                    child: const Text('拒絕'),
                  ),
                  if (human || provider != null)
                    FilledButton(
                      onPressed: _busy
                          ? null
                          : () {
                              final answer = _response.text.trim();
                              if (human && answer.isEmpty) return;
                              _response.clear();
                              unawaited(
                                _run((session, live) async {
                                  if (human) {
                                    final lease = await session.claim(i, live);
                                    await session.finish(
                                      lease,
                                      'completed',
                                      live,
                                      answer: answer,
                                    );
                                  } else {
                                    final agent = widget.agent(session, live);
                                    if (agent.destination != provider) {
                                      throw const FormatException();
                                    }
                                    await agent.answer(i);
                                  }
                                  return '已回覆電腦。';
                                }),
                              );
                            },
                      child: Text(human ? '送出這次回覆' : '同意這次模型回覆'),
                    ),
                ],
              ),
            ],
            if (!phone) ...[
              if (!i.expired && {'pending', 'running'}.contains(i.state))
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _run((session, live) async {
                          final result = await session.cancel(i, live);
                          return _status(result);
                        }),
                  child: const Text('取消這筆'),
                ),
              if (_journal != null && widget.canAsk && provider != null)
                TextButton(
                  onPressed: _busy ? null : () => _ask(i),
                  child: const Text('用上方問題查這筆'),
                ),
            ],
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('委派詳情 · ${i.key.substring(0, 8)}'),
              children: [
                SelectableText(
                  '來源：${phone ? widget.device.name : "Tako"}\n執行者：${phone ? (human ? "使用者" : "Tako") : "Codeaw"}\n'
                  '授權：${widget.grantId}\n父工作／根：${i.parent}\n子工作：${i.child}\n收據：${i.key} · v${i.revision}\n'
                  '截止：${DateTime.fromMillisecondsSinceEpoch(i.expiresAt)}\n最多 ${human ? 0 : 1} 次模型呼叫、零工具，不得再委派。',
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('助理互派'),
      actions: [
        if (_session != null)
          IconButton(
            tooltip: '鎖定',
            onPressed: _lock,
            icon: const Icon(Icons.lock_outline),
          ),
      ],
    ),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('${widget.device.name} · ${widget.api.server.origin}'),
          Text(
            '授權 ${widget.grantId} · ${DateTime.fromMillisecondsSinceEpoch(widget.expiresAt)} 到期',
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_note != null) Text(_note!),
          if (!_active)
            const Text('此授權或前景工作階段已失效。')
          else if (_session == null) ...[
            const Text('輸入配對電腦另行產生的 agents:delegate 金鑰。僅在這頁解鎖，請勿貼到聊天。'),
            TextField(
              controller: _secret,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '委派金鑰'),
            ),
            FilledButton(
              onPressed: _busy ? null : _unlock,
              child: const Text('解鎖與對帳'),
            ),
          ] else if (_ready) ...[
            if (_unconfirmed case final pending?) ...[
              Text('送達未知 · ${pending.key}。已鎖定新派工，不會重送。'),
              if (_now >= pending.expiresAt)
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _run((_, live) async {
                          if (!await _confirm('只解除本機鎖，不代表原工作失敗，可能已計費。請勿重送。') ||
                              !live()) {
                            return '未變更。';
                          }
                          await _journal!.resolve(pending);
                          return '本機鎖已解除。';
                        }),
                  child: const Text('承認結果未知並解除鎖定'),
                ),
            ],
            if (_journal == null)
              const Text('無安全收據儲存，已停用新派工。')
            else if (widget.provider == null || !widget.canAsk)
              const Text('請先啟用工具並選擇支援工具的文字模型。')
            else ...[
              Text(
                '只限這次。Tako（${widget.provider}）可自行回覆，或將你輸入的原文送往這部電腦。雙方各最多一次模型呼叫、可能計費。電腦仍須逐筆核准，不含聊天或檔案。',
              ),
              TextField(
                controller: _question,
                enabled: !_busy,
                maxLength: 1000,
                maxLines: 3,
                minLines: 1,
                decoration: const InputDecoration(labelText: '請助理判斷是否交給電腦'),
              ),
              FilledButton.tonal(
                onPressed:
                    _busy ||
                        _unconfirmed != null ||
                        _rows.any((r) => r.active) ||
                        _rows.length >= 8
                    ? null
                    : _ask,
                child: const Text('授權這次並詢問 Tako'),
              ),
            ],
            if (_reply != null) SelectableText('Tako：$_reply'),
            Text('本次授權 ${_rows.length}/8 · 同時一筆 · 最長兩分鐘'),
            for (final row in _rows) _item(row),
          ] else if (!_busy)
            TextButton(onPressed: _load, child: const Text('重新對帳')),
        ],
      ),
    ),
  );
}
