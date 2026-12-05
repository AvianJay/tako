import 'package:flutter/material.dart';

import '../../core/updates/app_update.dart';
import '../../data/settings_repository.dart';
import '../../l10n/gen/app_localizations.dart';
import '../../platform/android/app_updater.dart';

class AppUpdateScreen extends StatefulWidget {
  const AppUpdateScreen({
    super.key,
    required this.settings,
    this.updater,
    this.repository,
  });
  final SettingsRepository settings;
  // Tests stand in for the platform and GitHub.
  final AndroidAppUpdater? updater;
  final AppUpdateRepository? repository;
  @override
  State<AppUpdateScreen> createState() => _AppUpdateScreenState();
}

class _AppUpdateScreenState extends State<AppUpdateScreen> {
  static const _channelKey = 'updates.channel';
  late final _updater = widget.updater ?? AndroidAppUpdater();
  InstalledApp? _installed;
  UpdateChannel? _channel;
  AppUpdate? _update;
  bool _checking = false;
  bool _downloading = false;
  bool _available = false;
  double _progress = 0;
  String? _status;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _status = null;
      _update = null;
      _available = false;
    });
    try {
      final installed = _installed ?? await _updater.installedInfo();
      // A saved choice wins; otherwise follow the channel this build came from.
      final channel =
          _channel ??
          UpdateChannel.values.asNameMap()[await widget.settings.getString(
            _channelKey,
          )] ??
          installed.channel ??
          UpdateChannel.release;
      if (!mounted) return;
      setState(() {
        _installed = installed;
        _channel = channel;
      });
      final update = await (widget.repository ?? AppUpdateRepository()).check(
        channel,
        installed.abis,
      );
      if (!mounted) return;
      setState(() {
        _update = update;
        _available = update?.isNewerThan(installed) ?? false;
        _status = _available
            ? 'updateAvailable'
            : switch (channel) {
                UpdateChannel.release => 'updateCurrentRelease',
                UpdateChannel.nightly => 'updateCurrentNightly',
              };
      });
    } catch (_) {
      if (mounted) setState(() => _status = 'updateCheckFailed');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _selectChannel(UpdateChannel channel) {
    setState(() => _channel = channel);
    widget.settings.setString(_channelKey, channel.name).ignore();
    _check();
  }

  Future<void> _install() async {
    final update = _update;
    if (update == null || _downloading) return;
    setState(() {
      _downloading = true;
      _progress = 0;
      _status = null;
    });
    try {
      if (!await _updater.prepareInstall()) {
        if (mounted) setState(() => _status = 'updateInstallPermission');
        return;
      }
      await _updater.downloadAndInstall(
        update,
        onProgress: (received, total) {
          if (mounted) setState(() => _progress = received / total);
        },
      );
      if (mounted) setState(() => _status = 'updateInstallerOpened');
    } catch (_) {
      if (mounted) setState(() => _status = 'updateInstallFailed');
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final status = switch (_status) {
      'updateAvailable' => l.updateAvailable,
      'updateCurrentRelease' => l.updateCurrentRelease,
      'updateCurrentNightly' => l.updateCurrentNightly,
      'updateCheckFailed' => l.updateCheckFailed,
      'updateInstallPermission' => l.updateInstallPermission,
      'updateInstallerOpened' => l.updateInstallerOpened,
      'updateInstallFailed' => l.updateInstallFailed,
      _ => null,
    };
    return PopScope(
      canPop: !_downloading,
      child: Scaffold(
        appBar: AppBar(title: Text(l.appUpdates)),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(l.appUpdatesHelp),
                const SizedBox(height: 20),
                if (_channel case final channel?) ...[
                  Text(
                    l.updateChannel,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  SegmentedButton<UpdateChannel>(
                    segments: [
                      ButtonSegment(
                        value: UpdateChannel.release,
                        label: Text(l.updateChannelRelease),
                      ),
                      ButtonSegment(
                        value: UpdateChannel.nightly,
                        label: Text(l.updateChannelNightly),
                      ),
                    ],
                    selected: {channel},
                    onSelectionChanged: _checking || _downloading
                        ? null
                        : (selected) => _selectChannel(selected.single),
                  ),
                  const SizedBox(height: 8),
                  Text(l.updateChannelHelp),
                  const SizedBox(height: 20),
                ],
                if (_installed case final installed?)
                  Text(
                    '${l.installedVersion}: ${installed.version ?? installed.versionName}',
                  ),
                if (_update case final update?) ...[
                  const SizedBox(height: 12),
                  Text(
                    update.name,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text(
                    '${update.updatedAt.toLocal()} · ${(update.size / 1048576).toStringAsFixed(1)} MB',
                  ),
                  const SizedBox(height: 12),
                  SelectableText(update.notes),
                ],
                const SizedBox(height: 20),
                if (status != null) Text(status),
                if (_checking) const LinearProgressIndicator(),
                if (_downloading) ...[
                  LinearProgressIndicator(value: _progress),
                  Text('${(_progress * 100).round()}%'),
                ],
                const SizedBox(height: 16),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _checking || _downloading ? null : _check,
                      icon: const Icon(Icons.refresh),
                      label: Text(l.checkUpdates),
                    ),
                    if (_available && _update != null)
                      FilledButton.icon(
                        onPressed: _downloading || _checking ? null : _install,
                        icon: const Icon(Icons.system_update),
                        label: Text(l.downloadUpdate),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
