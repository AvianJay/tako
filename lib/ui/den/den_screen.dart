import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/app_controller.dart';
import '../../app/den_controller.dart';
import '../../core/den/den_client.dart';
import '../../l10n/gen/app_localizations.dart';
import 'codeaw_screen.dart';

/// The Den this device is signed in to: account, sync status, sign-out.
class DenScreen extends ConsumerWidget {
  const DenScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final app = ref.watch(appControllerProvider);
    final den = app.den;
    final account = den.account;
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    if (account == null) {
      return Scaffold(appBar: AppBar(title: Text(l.denTitle)));
    }
    final status = den.status;
    final synced = status.lastSyncedAt;
    final statusText = status.syncing
        ? l.denSyncing
        : status.error != null
        ? l.denSyncFailed(status.error!)
        : synced == null
        ? l.denNeverSynced
        : l.denSyncedAt(DateFormat.Md(l.localeName).add_Hm().format(synced));

    Future<void> signOut() async {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l.denSignOutTitle),
          content: Text(l.denSignOutBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l.denSignOut),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      await den.signOut();
      if (context.mounted) Navigator.pop(context);
    }

    return Scaffold(
      appBar: AppBar(title: Text(account.serverName)),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              ListTile(
                leading: CircleAvatar(
                  child: Text(
                    account.user.label.characters.first.toUpperCase(),
                  ),
                ),
                title: Text(account.user.label),
                subtitle: Text(
                  [
                    '@${account.user.username}',
                    if (account.user.isAdmin) l.denRoleAdmin,
                    account.server.toString(),
                  ].join(' · '),
                ),
              ),
              const SizedBox(height: 16),
              Text(l.denSync, style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            status.error != null
                                ? Icons.sync_problem_outlined
                                : Icons.cloud_done_outlined,
                            color: status.error != null
                                ? theme.colorScheme.error
                                : theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              statusText,
                              key: const ValueKey('den-sync-status'),
                            ),
                          ),
                          if (status.live)
                            Chip(
                              label: Text(l.denLive),
                              visualDensity: VisualDensity.compact,
                            ),
                        ],
                      ),
                      if (status.pending > 0) ...[
                        const SizedBox(height: 8),
                        Text(
                          l.denPendingChanges(status.pending),
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                      if (status.syncing) ...[
                        const SizedBox(height: 12),
                        const LinearProgressIndicator(),
                      ],
                      const SizedBox(height: 12),
                      Align(
                        alignment: Alignment.centerRight,
                        child: FilledButton.tonalIcon(
                          onPressed: status.syncing
                              ? null
                              : () => unawaited(den.syncNow()),
                          icon: const Icon(Icons.sync),
                          label: Text(l.denSyncNow),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(l.denSyncScope, style: theme.textTheme.bodySmall),
              if (den.info != null) ...[
                const SizedBox(height: 24),
                Card(
                  margin: EdgeInsets.zero,
                  child: SwitchListTile(
                    key: const ValueKey('den-cloud'),
                    secondary: const Icon(Icons.cloud_sync_outlined),
                    title: Text(l.denCloudTitle),
                    subtitle: Text(
                      den.cloudAvailable
                          ? l.denCloudBody
                          : l.denCloudUnavailable,
                    ),
                    isThreeLine: true,
                    value: den.cloudAvailable && den.cloudPreferred,
                    onChanged: den.cloudAvailable
                        ? (value) => unawaited(den.setCloudPreferred(value))
                        : null,
                  ),
                ),
              ],
              if (den.codeaw case final api?) ...[
                const SizedBox(height: 16),
                Card(
                  margin: EdgeInsets.zero,
                  child: ListTile(
                    key: const ValueKey('den-codeaw'),
                    leading: const Icon(Icons.computer_outlined),
                    title: Text(l.codeawTitle),
                    subtitle: Text(l.codeawHelp),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (context) => ListenableBuilder(
                          listenable: den,
                          builder: (context, _) => identical(den.codeaw, api)
                              ? CodeawScreen(api: api, server: account.server)
                              : Scaffold(
                                  appBar: AppBar(title: Text(l.codeawTitle)),
                                  body: Center(child: Text(l.codeawFailed)),
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
              if (den.cloudAvailable) ...[
                const SizedBox(height: 24),
                Text(l.denTasks, style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                DenTasks(
                  den: den,
                  signature: [
                    for (final run in den.runs.values)
                      '${run.id}:${run.status}',
                  ].join(','),
                  onOpen: (conversationId) async {
                    if (app.busy) return;
                    Navigator.popUntil(context, (route) => route.isFirst);
                    await app.openConversation(conversationId);
                  },
                ),
              ],
              if (den.info?.features.contains('connectors') ?? false) ...[
                const SizedBox(height: 24),
                Text(l.denConnectors, style: theme.textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(l.denConnectorsHelp, style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
                if (den.connectors.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(l.denConnectorsEmpty),
                  )
                else
                  Card(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: [
                        for (final connector in den.connectors)
                          ListTile(
                            key: ValueKey('den-connector-${connector.id}'),
                            leading: Icon(
                              connector.enabled && connector.ready
                                  ? Icons.extension_outlined
                                  : Icons.extension_off_outlined,
                            ),
                            title: Text(
                              connector.displayName.isEmpty
                                  ? connector.name
                                  : connector.displayName,
                            ),
                            subtitle: Text(
                              [
                                if (connector.shared) l.denConnectorShared,
                                if (!connector.enabled)
                                  l.denConnectorOff
                                else if (connector.auth == 'oauth' &&
                                    connector.connected != true)
                                  l.denConnectorSignIn
                                else if (connector.error != null)
                                  l.denConnectorUnavailable
                                else if (connector.toolCount != null)
                                  l.denConnectorTools(connector.toolCount!),
                              ].join(' · '),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
              const SizedBox(height: 24),
              ListTile(
                leading: const Icon(Icons.open_in_browser),
                title: Text(l.denOpenWeb),
                subtitle: Text(l.denOpenWebHelp),
                onTap: () => unawaited(app.services.openLink(account.server)),
              ),
              ListTile(
                key: const ValueKey('den-sign-out'),
                leading: Icon(Icons.logout, color: theme.colorScheme.error),
                title: Text(
                  l.denSignOut,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
                onTap: () => unawaited(signOut()),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The account's latest cloud runs, reloaded when one starts or ends.
class DenTasks extends StatefulWidget {
  const DenTasks({
    super.key,
    required this.den,
    required this.signature,
    required this.onOpen,
  });

  final DenController den;

  /// Changes when a run starts or ends.
  final String signature;
  final Future<void> Function(String conversationId) onOpen;

  @override
  State<DenTasks> createState() => _DenTasksState();
}

class _DenTasksState extends State<DenTasks> {
  late Future<List<DenRun>> _runs = widget.den.recentRuns();

  @override
  void didUpdateWidget(DenTasks old) {
    super.didUpdateWidget(old);
    if (old.signature != widget.signature) _runs = widget.den.recentRuns();
  }

  String _status(DenRun run, AppLocalizations l) => switch (run.status) {
    'queued' => l.denRunStatusQueued,
    'running' => l.denRunStatusRunning,
    'done' => l.denRunStatusDone,
    'stopped' => l.denRunStatusStopped,
    _ => l.denRunStatusError,
  };

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return FutureBuilder<List<DenRun>>(
      future: _runs,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Padding(
            padding: EdgeInsets.all(16),
            child: LinearProgressIndicator(),
          );
        }
        final runs = snapshot.data;
        if (runs == null || runs.isEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              snapshot.hasError ? l.denTasksLoadFailed : l.denTasksEmpty,
              style: theme.textTheme.bodySmall,
            ),
          );
        }
        return Card(
          margin: EdgeInsets.zero,
          child: Column(
            children: [
              for (final run in runs.take(10))
                ListTile(
                  key: ValueKey('den-task-${run.id}'),
                  leading: run.active
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(switch (run.status) {
                          'done' => Icons.check_circle_outline,
                          'stopped' => Icons.stop_circle_outlined,
                          _ => Icons.error_outline,
                        }),
                  title: Text(
                    run.title.isEmpty ? l.denRunUntitled : run.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    [
                      _status(run, l),
                      run.model,
                      if (run.createdAt case final at?)
                        DateFormat.Md(
                          l.localeName,
                        ).add_Hm().format(at.toLocal()),
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: run.active
                      ? IconButton(
                          tooltip: l.stop,
                          icon: const Icon(Icons.stop_rounded),
                          onPressed: () => unawaited(
                            widget.den
                                .stopRun(run.conversationId)
                                .catchError((Object _) {}),
                          ),
                        )
                      : null,
                  onTap: () => unawaited(widget.onOpen(run.conversationId)),
                ),
            ],
          ),
        );
      },
    );
  }
}
