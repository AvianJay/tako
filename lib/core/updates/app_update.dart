import 'dart:convert';

import 'package:http/http.dart' as http;

import '../util/json.dart';

/// Numbered GitHub releases, or the nightly build of `main`.
enum UpdateChannel { release, nightly }

/// `major.minor.patch` with the optional build number from pubspec.yaml.
class AppVersion {
  const AppVersion(this.major, this.minor, this.patch, [this.build]);
  final int major;
  final int minor;
  final int patch;
  final int? build;

  static final _pattern = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?$');

  static AppVersion? tryParse(String? text) {
    final match = _pattern.firstMatch(text ?? '');
    final numbers = [
      for (var i = 1; i <= 4; i++) int.tryParse(match?.group(i) ?? ''),
    ];
    if (numbers.take(3).contains(null)) return null;
    return AppVersion(numbers[0]!, numbers[1]!, numbers[2]!, numbers[3]);
  }

  /// Build numbers count only when both versions have one.
  int compareTo(AppVersion other) => [
    major - other.major,
    minor - other.minor,
    patch - other.patch,
    if (build case final build? when other.build != null) build - other.build!,
  ].firstWhere((d) => d != 0, orElse: () => 0).sign;

  @override
  String toString() => '$major.$minor.$patch${build == null ? '' : '+$build'}';
}

/// What the running build reports about itself.
class InstalledApp {
  const InstalledApp({
    required this.abis,
    required this.versionName,
    required this.installedAt,
    this.version,
    this.commit = '',
    this.channel,
  });
  final List<String> abis;
  final String versionName;
  final DateTime installedAt;
  final AppVersion? version;

  /// The full commit that CI built; empty for local builds.
  final String commit;

  /// The channel that CI built for; null for local builds.
  final UpdateChannel? channel;
}

class AppUpdate {
  const AppUpdate({
    required this.channel,
    required this.name,
    required this.notes,
    required this.url,
    required this.commit,
    required this.updatedAt,
    required this.size,
    this.version,
    this.digest,
  });
  final UpdateChannel channel;
  final String name;
  final String notes;
  final Uri url;
  final String commit;
  final DateTime updatedAt;
  final int size;
  final AppVersion? version;
  final String? digest;

  bool isNewerThan(InstalledApp installed) {
    final order = switch ((version, installed.version)) {
      (final offered?, final current?) => offered.compareTo(current),
      _ => null,
    };
    // Android refuses a lower version code.
    if (order != null && order < 0) return false;
    // Each release raises the version; nightlies of one version differ only
    // in their commit.
    if (channel == UpdateChannel.release) return order != null && order > 0;
    return installed.commit.isNotEmpty && commit.isNotEmpty
        ? !installed.commit.startsWith(commit)
        : updatedAt.isAfter(installed.installedAt);
  }
}

class AppUpdateRepository {
  AppUpdateRepository({http.Client Function()? clientFactory})
    : _clientFactory = clientFactory ?? http.Client.new;
  final http.Client Function() _clientFactory;
  static const repository = 'AvianJay/tako';
  static const architectures = ['arm64-v8a', 'armeabi-v7a', 'x86_64'];
  static final _releaseTag = RegExp(r'^v\d+\.\d+\.\d+$');

  /// Returns null while the channel has no published release.
  Future<AppUpdate?> check(
    UpdateChannel channel,
    List<String> supportedAbis,
  ) async {
    final abi = supportedAbis.where(architectures.contains).firstOrNull;
    if (abi == null) throw const FormatException('Unsupported architecture');
    final client = _clientFactory();
    try {
      final path = switch (channel) {
        UpdateChannel.release => 'latest',
        UpdateChannel.nightly => 'tags/nightly',
      };
      final response = await client
          .get(
            Uri.https('api.github.com', '/repos/$repository/releases/$path'),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'Tako-Updater',
            },
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode == 404) return null;
      if (response.statusCode != 200) {
        throw const FormatException('Update check failed');
      }
      final release = tryDecodeObject(utf8.decode(response.bodyBytes));
      final tag = asString(release?['tag_name']) ?? '';
      final expectedTag = switch (channel) {
        UpdateChannel.release =>
          _releaseTag.hasMatch(tag) && release?['prerelease'] != true,
        UpdateChannel.nightly => tag == 'nightly',
      };
      if (release == null || release['draft'] == true || !expectedTag) {
        throw const FormatException('Invalid release');
      }
      final fileName = 'tako-full-$abi.apk';
      final asset = (asList(release['assets']) ?? [])
          .map(asMap)
          .where((a) => a?['name'] == fileName && a?['state'] == 'uploaded')
          .firstOrNull;
      if (asset == null) throw const FormatException('APK unavailable');
      final expected = Uri.https(
        'github.com',
        '/$repository/releases/download/$tag/$fileName',
      );
      final url = Uri.tryParse(asString(asset['browser_download_url']) ?? '');
      final size = asInt(asset['size']) ?? 0;
      final updatedAt = DateTime.tryParse(asString(asset['updated_at']) ?? '');
      if (url != expected || size <= 0 || updatedAt == null) {
        throw const FormatException('Invalid APK asset');
      }
      final notes = asString(release['body']) ?? '';
      final commit =
          RegExp(
            r'Built from ([0-9a-f]{7,40})\b',
          ).firstMatch(notes)?.group(1) ??
          '';
      final stated = AppVersion.tryParse(
        RegExp(
          r'\bversion (\d+\.\d+\.\d+(?:\+\d+)?)',
        ).firstMatch(notes)?.group(1),
      );
      // A release is named by its tag; the notes add only its build number.
      final tagged = AppVersion.tryParse(tag);
      final version = tagged == null || stated?.compareTo(tagged) == 0
          ? stated
          : tagged;
      final digest = asString(asset['digest']);
      if (digest != null &&
          !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest)) {
        throw const FormatException('Invalid APK digest');
      }
      return AppUpdate(
        channel: channel,
        name:
            asString(release['name']) ??
            (channel == UpdateChannel.release ? tag : 'Nightly'),
        notes: notes,
        url: expected,
        commit: commit,
        updatedAt: updatedAt,
        size: size,
        version: version,
        digest: digest,
      );
    } finally {
      client.close();
    }
  }
}
