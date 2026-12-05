import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tako/core/updates/app_update.dart';

Map<String, Object?> _release({
  String tag = 'nightly',
  String abi = 'arm64-v8a',
  String? url,
  String? digest,
  String state = 'uploaded',
  String version = '0.5.0+12',
  bool prerelease = false,
}) => {
  'tag_name': tag,
  'name': tag == 'nightly' ? 'Nightly ($version)' : 'Tako $tag',
  'prerelease': prerelease,
  'body': 'Built from abc1234 on 2026-10-13, version $version.',
  'assets': [
    {
      'name': 'tako-full-$abi.apk',
      'state': state,
      'size': 1234,
      'updated_at': '2026-10-13T00:00:00Z',
      'browser_download_url':
          url ??
          'https://github.com/AvianJay/tako/releases/download/$tag/tako-full-$abi.apk',
      'digest': ?digest,
    },
  ],
};

AppUpdateRepository _repository(
  Map<String, Object?>? release, {
  String path = 'tags/nightly',
}) => AppUpdateRepository(
  clientFactory: () => MockClient((request) async {
    expect(
      request.url.toString(),
      'https://api.github.com/repos/AvianJay/tako/releases/$path',
    );
    return release == null
        ? http.Response('{"message":"Not Found"}', 404)
        : http.Response(jsonEncode(release), 200);
  }),
);

Future<AppUpdate> _releaseUpdate(Map<String, Object?> release) async =>
    (await _repository(
      release,
      path: 'latest',
    ).check(UpdateChannel.release, ['arm64-v8a']))!;

InstalledApp _installed({
  String version = '0.5.0+12',
  String commit = '',
  DateTime? installedAt,
}) => InstalledApp(
  abis: const ['arm64-v8a'],
  versionName: version.split('+').first,
  version: AppVersion.tryParse(version),
  commit: commit,
  installedAt: installedAt ?? DateTime.utc(2020),
);

void main() {
  for (final abi in AppUpdateRepository.architectures) {
    test('selects the full APK for $abi', () async {
      final update = await _repository(
        _release(abi: abi),
      ).check(UpdateChannel.nightly, [abi]);
      expect(update!.url.path, endsWith('/tako-full-$abi.apk'));
      expect(update.commit, 'abc1234');
      expect(update.size, 1234);
      expect(update.version.toString(), '0.5.0+12');
    });
  }
  test(
    'same version nightlies compare embedded commit, not install time',
    () async {
      final update = (await _repository(
        _release(),
      ).check(UpdateChannel.nightly, ['arm64-v8a']))!;
      expect(
        update.isNewerThan(_installed(commit: 'abc1234${'0' * 33}')),
        isFalse,
      );
      expect(
        update.isNewerThan(
          _installed(
            commit: 'def1234${'0' * 33}',
            installedAt: DateTime.utc(2030),
          ),
        ),
        isTrue,
      );
      expect(
        update.isNewerThan(_installed(installedAt: DateTime.utc(2030))),
        isFalse,
      );
    },
  );
  test('nightly never offers a lower version', () async {
    final update = (await _repository(
      _release(),
    ).check(UpdateChannel.nightly, ['arm64-v8a']))!;
    expect(
      update.isNewerThan(
        _installed(version: '0.6.0+13', commit: 'def1234${'0' * 33}'),
      ),
      isFalse,
    );
  });
  test('release channel reads the latest release and its tag', () async {
    final update = await _releaseUpdate(
      _release(tag: 'v0.6.0', version: '0.6.0+20'),
    );
    expect(update.channel, UpdateChannel.release);
    expect(
      update.url.toString(),
      'https://github.com/AvianJay/tako/releases/download/v0.6.0/tako-full-arm64-v8a.apk',
    );
    expect(update.version.toString(), '0.6.0+20');
    // Notes for another version cannot override the tag.
    final mislabeled = await _releaseUpdate(
      _release(tag: 'v0.6.0', version: '0.7.0+30'),
    );
    expect(mislabeled.version.toString(), '0.6.0');
  });
  test('release channel offers only a higher version', () async {
    final update = await _releaseUpdate(
      _release(tag: 'v0.6.0', version: '0.6.0+20'),
    );
    expect(update.isNewerThan(_installed(version: '0.5.0+19')), isTrue);
    expect(update.isNewerThan(_installed(version: '0.6.0+19')), isTrue);
    // An installed nightly of the same version is kept.
    expect(
      update.isNewerThan(
        _installed(version: '0.6.0+20', commit: 'def1234${'0' * 33}'),
      ),
      isFalse,
    );
    expect(update.isNewerThan(_installed(version: '0.7.0+1')), isFalse);
    // Without a build number in the notes, the tag's version decides.
    final tagOnly = await _releaseUpdate({
      ..._release(tag: 'v0.6.0'),
      'body': 'Hand-written notes.',
    });
    expect(tagOnly.isNewerThan(_installed(version: '0.6.0+19')), isFalse);
    expect(tagOnly.isNewerThan(_installed(version: '0.5.9+99')), isTrue);
  });
  test('a channel without a published release has no update', () async {
    expect(
      await _repository(
        null,
        path: 'latest',
      ).check(UpdateChannel.release, ['arm64-v8a']),
      isNull,
    );
  });
  test(
    'rejects missing architecture, unfinished upload and untrusted URLs',
    () async {
      for (final release in [
        _release(abi: 'x86_64'),
        _release(state: 'new'),
        _release(url: 'https://evil.invalid/tako-full-arm64-v8a.apk'),
        _release(
          url:
              'https://github.com/AvianJay/tako/releases/download/nightly/tako-play-arm64-v8a.apk',
        ),
        _release(digest: 'sha256:invalid'),
        _release(tag: 'v0.6.0'),
      ]) {
        await expectLater(
          _repository(release).check(UpdateChannel.nightly, ['arm64-v8a']),
          throwsFormatException,
        );
      }
      for (final release in [
        _release(),
        _release(tag: 'v0.6.0', prerelease: true),
        _release(tag: 'v0.6.0-beta'),
        _release(
          tag: 'v0.6.0',
          url:
              'https://github.com/AvianJay/tako/releases/download/nightly/tako-full-arm64-v8a.apk',
        ),
      ]) {
        await expectLater(
          _repository(
            release,
            path: 'latest',
          ).check(UpdateChannel.release, ['arm64-v8a']),
          throwsFormatException,
        );
      }
    },
  );
  test('accepts GitHub sha256 asset digest', () async {
    final digest = 'sha256:${'a' * 64}';
    expect(
      (await _repository(
        _release(digest: digest),
      ).check(UpdateChannel.nightly, ['arm64-v8a']))!.digest,
      digest,
    );
  });
  test('parses and orders versions', () {
    expect(AppVersion.tryParse('v1.2.3').toString(), '1.2.3');
    expect(AppVersion.tryParse('1.2.3+4').toString(), '1.2.3+4');
    for (final text in ['1.2', 'nightly', '1.2.3-beta', '', null]) {
      expect(AppVersion.tryParse(text), isNull, reason: text);
    }
    int compare(String a, String b) =>
        AppVersion.tryParse(a)!.compareTo(AppVersion.tryParse(b)!);
    expect(compare('1.10.0', '1.9.9'), 1);
    expect(compare('1.2.3+4', '1.2.3+5'), -1);
    expect(compare('1.2.3', '1.2.3+5'), 0);
  });
}
