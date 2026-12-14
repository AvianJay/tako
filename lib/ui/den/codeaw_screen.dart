import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../core/den/codeaw.dart';
import '../../core/den/den_client.dart';
import '../../l10n/gen/app_localizations.dart';
import 'codeaw_services_panel.dart';

/// Only open while this screen is visible. No background worker, persisted
/// response cache, account-wide event payload, or membership inferred by URL.
class CodeawScreen extends StatefulWidget {
  const CodeawScreen({required this.api, required this.server, super.key});
  final CodeawApi api;
  final Uri server;

  @override
  State<CodeawScreen> createState() => _CodeawScreenState();
}

class _CodeawScreenState extends State<CodeawScreen> {
  final _activity = CodeawActivity();
  late final AppLifecycleListener _lifecycle;
  Timer? _timer;
  Timer? _expiry;
  Completer<void>? _cancel;
  StreamSubscription<void>? _subscription;
  int _epoch = 0;
  List<CodeawDevice>? _devices;
  CodeawRun? _detail;
  CodeawPair? _pair;
  bool _failed = false;
  bool _busy = false;
  bool _active = false;
  int _generation = 0;
  int _lookup = 0;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: _start,
      onHide: () => setState(_stop),
    );
    _start();
  }

  void _start() {
    if (_active) return;
    _active = true;
    _watch();
    unawaited(_load());
    _timer = Timer.periodic(const Duration(seconds: 45), (_) {
      _watch();
      unawaited(_load());
    });
  }

  void _stop() {
    _active = false;
    _busy = false;
    ++_epoch;
    ++_generation;
    ++_lookup;
    _timer?.cancel();
    _expiry?.cancel();
    _cancel?.complete();
    unawaited(_subscription?.cancel());
    _subscription = null;
    _cancel = null;
    _devices = null;
    _detail = null;
    _pair = null;
    _activity.update([]);
  }

  @override
  void dispose() {
    _stop();
    _lifecycle.dispose();
    super.dispose();
  }

  void _watch() {
    if (_cancel != null) return;
    final cancel = _cancel = Completer<void>();
    void done() {
      if (!identical(_cancel, cancel)) return;
      _cancel = null;
      cancel.complete();
      _subscription = null;
      // A stream can close on revocation. Do not keep displaying a cached
      // detail while waiting for the next scheduled reconnect.
      if (mounted && _active) {
        setState(() {
          _detail = null;
          _devices = null;
          _pair = null;
        });
        unawaited(_load());
      }
    }

    _subscription = widget.api
        .codeawNotices(cancel.future)
        .listen(
          (_) {
            if (identical(_cancel, cancel)) unawaited(_load());
          },
          onError: (Object _) => done(),
          onDone: done,
          cancelOnError: true,
        );
  }

  void _error() {
    if (!mounted || !_active) return;
    ++_lookup;
    setState(() {
      _failed = true;
      _devices = null;
      _detail = null;
      _pair = null;
    });
  }

  Future<void> _load() async {
    if (!_active) return;
    final generation = ++_generation;
    try {
      final devices = await widget.api.codeawDevices();
      if (!mounted || !_active || generation != _generation) return;
      final changed = _activity.update(devices);
      final previous = _devices;
      final detail = _detail;
      final current = devices
          .expand((d) => d.runs)
          .where((r) => r.ref == detail?.ref)
          .firstOrNull;
      setState(() {
        _failed = false;
        _devices = devices;
        if (previous != null &&
            devices.any((d) => !previous.any((p) => p.id == d.id))) {
          _pair = null;
        }
        if (current == null || current.revision != detail?.revision) {
          _detail = null;
        }
      });
      if (current != null && current.revision != detail?.revision) {
        unawaited(_open(current.ref));
      }
      if (changed.isNotEmpty && ModalRoute.of(context)?.isCurrent == true) {
        final l = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              changed
                  .map(
                    (run) =>
                        '${run.ref.id.substring(0, 8)} · ${l.codeawState(run.state)}',
                  )
                  .take(3)
                  .join('\n'),
            ),
          ),
        );
      }
    } on Object {
      if (generation == _generation) _error();
    }
  }

  Future<void> _open(CodeawRef ref) async {
    final lookup = ++_lookup;
    setState(() => _detail = null);
    try {
      final value = await widget.api.codeawDetail(ref);
      if (!mounted || !_active || lookup != _lookup) return;
      final summary = _devices
          ?.expand((d) => d.runs)
          .where((r) => r.ref == ref)
          .firstOrNull;
      if (value.ref != ref ||
          summary == null ||
          value.revision < summary.revision) {
        _error();
        return;
      }
      setState(() => _detail = value);
    } on Object {
      if (lookup == _lookup) _error();
    }
  }

  Future<void> _link() async {
    final epoch = _epoch;
    final l = AppLocalizations.of(context);
    var text = '';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.codeawOpenLink),
        content: TextField(
          decoration: const InputDecoration(hintText: 'tako://codeaw/…'),
          onChanged: (value) => text = value,
          maxLength: 128,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.codeawOpenLink),
          ),
        ],
      ),
    );
    if (!mounted || !_active || epoch != _epoch || accepted != true) return;
    final ref = CodeawRef.parse(text.trim());
    if (ref == null) {
      _error();
      return;
    }
    await _open(ref);
  }

  Future<void> _pairComputer() async {
    final epoch = _epoch;
    final l = AppLocalizations.of(context);
    var name = 'Codeaw';
    var shareRuns = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, change) => AlertDialog(
          title: Text(l.codeawPair),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                initialValue: name,
                maxLength: 48,
                onChanged: (value) => change(() => name = value),
                decoration: InputDecoration(labelText: l.codeawPairName),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l.codeawConsent),
                value: shareRuns,
                onChanged: (value) => change(() => shareRuns = value),
              ),
              Text(l.codeawConsentHint),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.cancel),
            ),
            FilledButton(
              key: const ValueKey('codeaw-confirm'),
              onPressed: name.trim().isEmpty
                  ? null
                  : () => Navigator.pop(context, true),
              child: Text(l.codeawPair),
            ),
          ],
        ),
      ),
    );
    if (!mounted || !_active || epoch != _epoch || confirmed != true) return;
    setState(() => _busy = true);
    try {
      final pair = await widget.api.pairCodeaw(
        name.trim(),
        shareRuns: shareRuns,
      );
      if (!mounted || !_active || epoch != _epoch) return;
      if (!pair.expiresAt.isAfter(DateTime.now())) {
        _error();
        return;
      }
      setState(() => _pair = pair);
      _expiry?.cancel();
      _expiry = Timer(pair.expiresAt.difference(DateTime.now()), () {
        if (mounted) setState(() => _pair = null);
      });
    } on Object {
      if (epoch == _epoch) _error();
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  Future<void> _revoke(CodeawDevice device) async {
    final epoch = _epoch;
    final l = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.codeawRevoke),
        content: Text('${device.name}\n${l.codeawRevokeBody}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
          FilledButton(
            key: const ValueKey('codeaw-revoke-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.codeawRevoke),
          ),
        ],
      ),
    );
    if (!mounted || !_active || epoch != _epoch || confirmed != true) return;
    setState(() => _busy = true);
    try {
      await widget.api.revokeCodeaw(device.id);
      if (mounted && _active && epoch == _epoch) await _load();
    } on Object {
      if (epoch == _epoch) _error();
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final date = DateFormat.yMd(l.localeName).add_Hms();
    String when(DateTime value) => date.format(value.toLocal());
    final devices = _devices;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.codeawTitle),
        actions: [
          IconButton(
            onPressed: _link,
            icon: const Icon(Icons.link),
            tooltip: l.codeawOpenLink,
          ),
          IconButton(
            onPressed: _load,
            icon: const Icon(Icons.refresh),
            tooltip: MaterialLocalizations.of(
              context,
            ).refreshIndicatorSemanticLabel,
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Text(l.codeawHelp),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  key: const ValueKey('codeaw-pair'),
                  onPressed: _busy || _pair != null ? null : _pairComputer,
                  icon: const Icon(Icons.add),
                  label: Text(l.codeawPair),
                ),
              ),
              if (_pair case final pair?)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(l.codeawPairHelp),
                        const SizedBox(height: 8),
                        const SelectableText('codeaw-bridge den pair'),
                        SelectableText(widget.server.toString()),
                        const SizedBox(height: 8),
                        SelectableText(
                          pair.code,
                          style: theme.textTheme.headlineSmall,
                        ),
                        Text('${l.codeawExpires}: ${when(pair.expiresAt)}'),
                      ],
                    ),
                  ),
                ),
              if (_failed)
                ListTile(
                  title: Text(l.codeawFailed),
                  trailing: TextButton(onPressed: _load, child: Text(l.retry)),
                )
              else if (devices == null)
                const LinearProgressIndicator()
              else if (devices.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Text(l.codeawEmpty),
                )
              else
                for (final device in devices)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(
                              device.online
                                  ? Icons.computer
                                  : Icons.cloud_off_outlined,
                            ),
                            title: Text(device.name),
                            subtitle: Text(
                              [
                                device.online
                                    ? l.codeawOnline
                                    : l.codeawOffline,
                                if (device.lastSeen case final time?)
                                  '${l.codeawLastSeen}: ${when(time)}',
                                if (device.agents.isNotEmpty)
                                  '${l.codeawAgents}: ${device.agents.join(', ')}',
                                '${l.codeawExpires}: ${when(device.expiresAt)}',
                              ].join('\n'),
                            ),
                          ),
                          if (widget.api case final DenClient client)
                            CodeawServicesPanel(
                              key: ValueKey('services-${device.id}'),
                              api: client,
                              device: device,
                            ),
                          if (!device.shareRuns)
                            Text(l.codeawPresenceOnly)
                          else if (device.runs.isEmpty)
                            Text(l.codeawNoRuns)
                          else
                            for (final run in device.runs) ...[
                              const Divider(),
                              ListTile(
                                key: ValueKey(run.ref.link),
                                contentPadding: EdgeInsets.zero,
                                title: Text(
                                  '${l.codeawKind(run.kind)} · ${run.ref.id.substring(0, 8)}',
                                ),
                                subtitle: Text(
                                  [
                                    l.codeawState(run.state),
                                    if (run.attention case final kind?)
                                      l.codeawAttention(kind),
                                  ].join('\n'),
                                ),
                                trailing: Icon(
                                  _detail?.ref == run.ref
                                      ? Icons.expand_less
                                      : Icons.expand_more,
                                ),
                                onTap: () {
                                  if (_detail?.ref == run.ref) {
                                    ++_lookup;
                                    setState(() => _detail = null);
                                  } else {
                                    unawaited(_open(run.ref));
                                  }
                                },
                              ),
                              if (_detail case final detail?
                                  when detail.ref == run.ref)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        l.codeawDetails,
                                        style: theme.textTheme.titleSmall,
                                      ),
                                      Text(
                                        '${l.codeawStarted}: ${when(detail.createdAt!)}\n${l.codeawUpdated}: ${when(detail.updatedAt!)}',
                                      ),
                                      Text(
                                        '${l.codeawAttempt}: ${detail.attempt} · ${l.codeawRevision}: ${detail.revision}',
                                      ),
                                      SelectableText(
                                        detail.ref.link,
                                        style: theme.textTheme.bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          TextButton(
                            onPressed: _busy ? null : () => _revoke(device),
                            child: Text(l.codeawRevoke),
                          ),
                        ],
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}
