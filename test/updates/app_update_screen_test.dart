import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/updates/app_update.dart';
import 'package:tako/data/database.dart';
import 'package:tako/data/settings_repository.dart';
import 'package:tako/l10n/gen/app_localizations.dart';
import 'package:tako/platform/android/app_updater.dart';
import 'package:tako/ui/settings/app_update_screen.dart';

class _InstalledNightly extends AndroidAppUpdater {
  @override
  Future<InstalledApp> installedInfo() async => InstalledApp(
    abis: const ['arm64-v8a'],
    versionName: '0.5.0',
    version: AppVersion.tryParse('0.5.0+12'),
    commit: 'def1234${'0' * 33}',
    channel: UpdateChannel.nightly,
    installedAt: DateTime.utc(2026),
  );
}

Map<String, Object?> _release(String tag, String version) => {
  'tag_name': tag,
  'name': tag,
  'body': 'Built from abc1234 on 2026-10-13, version $version.',
  'assets': [
    {
      'name': 'tako-full-arm64-v8a.apk',
      'state': 'uploaded',
      'size': 1234,
      'updated_at': '2026-10-13T00:00:00Z',
      'browser_download_url':
          'https://github.com/AvianJay/tako/releases/download/$tag/tako-full-arm64-v8a.apk',
    },
  ],
};

void main() {
  testWidgets('starts on the build channel and remembers a switch', (
    tester,
  ) async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final settings = SettingsRepository(database);
    final requested = <String>[];
    final repository = AppUpdateRepository(
      clientFactory: () => MockClient((request) async {
        requested.add(request.url.path.split('/releases/').last);
        return http.Response(
          jsonEncode(switch (requested.last) {
            'latest' => _release('v0.5.0', '0.5.0+12'),
            _ => _release('nightly', '0.5.0+12'),
          }),
          200,
        );
      }),
    );
    Future<void> open() async {
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AppUpdateScreen(
            settings: settings,
            updater: _InstalledNightly(),
            repository: repository,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    SegmentedButton<UpdateChannel> selector() =>
        tester.widget<SegmentedButton<UpdateChannel>>(
          find.byType(SegmentedButton<UpdateChannel>),
        );

    await open();
    expect(requested, ['tags/nightly']);
    expect(selector().selected, {UpdateChannel.nightly});
    expect(find.text('An update is available.'), findsOneWidget);
    expect(find.text('Installed version: 0.5.0+12'), findsOneWidget);

    await tester.tap(find.text('Release'));
    await tester.pumpAndSettle();
    expect(requested.last, 'latest');
    expect(find.text('No newer release is available.'), findsOneWidget);
    expect(find.text('Download and install'), findsNothing);
    expect(await settings.getString('updates.channel'), 'release');

    await open();
    expect(requested.last, 'latest');
    expect(selector().selected, {UpdateChannel.release});
  });
}
