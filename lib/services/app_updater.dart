import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// In-app update from GitHub releases — no Play Store, no manual
/// download. The flow, exactly like Moan's updater:
///   1. Ask the GitHub API for the latest release of [githubRepo].
///   2. If its tag is newer than the installed version, pick the
///      APK asset that matches this phone's ABI (arm64-v8a on the
///      realme 7 Pro) — the 3 split APKs come from `flutterrelease`.
///   3. Download it with a progress bar, then open it in the
///      system installer. Android asks once to allow "Install
///      unknown apps" for burak (system rule for sideloaded apps);
///      after that the update installs over the current app and all
///      chats, login and settings stay as they are.
///
/// A failed check (offline, GitHub API down, rate limit) returns
/// null AND sets [lastCheckError] — the Update screen shows that
/// reason instead of lying "You are up to date". The silent
/// auto-check on launch still stays silent (it only shows a dialog
/// when an update really exists).
///
/// The public GitHub API allows 60 unauthenticated requests per
/// hour per IP — and on a shared mobile/Wi-Fi network that IP is
/// shared with many people, so the limit CAN run out. To survive
/// that, the last release JSON + ETag are cached: a repeat check
/// sends If-None-Match, and GitHub's 304 reply does not count
/// against the limit.
class UpdateInfo {
  const UpdateInfo({
    required this.tag,
    required this.version,
    required this.notes,
    required this.downloadUrl,
    required this.fileName,
    required this.sizeBytes,
  });

  /// GitHub tag, e.g. v1.0.5.
  final String tag;

  /// Tag without the leading v, e.g. 1.0.5.
  final String version;

  /// Release notes (the GitHub release body, may be empty).
  final String notes;

  /// Direct download link of the APK asset for this phone.
  final String downloadUrl;

  /// Asset file name, e.g. burak-v1.0.5-arm64-v8a.apk.
  final String fileName;

  /// Asset size in bytes (0 when GitHub does not report it).
  final int sizeBytes;
}

class AppUpdater {
  AppUpdater._();
  static final AppUpdater instance = AppUpdater._();

  /// *** CHANGE THIS to the repo the releases are published to ***
  /// (owner/repo). It must be the same repo `flutterrelease`
  /// pushes the tags + APKs to, or the app will never find an
  /// update. Public repo: no token needed.
  static const githubRepo = 'masudibnbelat/burak';

  static const _apkName = 'burak-update.apk';

  bool _checkedThisLaunch = false;
  String? _currentVersion;

  /// Why the last check failed (null when it succeeded, even when
  /// there is no newer version). The Update screen shows this.
  String? lastCheckError;

  /// Installed version, e.g. 1.0.4 (from pubspec.yaml, no +build).
  Future<String> currentVersion() async {
    _currentVersion ??= (await PackageInfo.fromPlatform()).version;
    return _currentVersion!;
  }

  /// Ask GitHub for the latest release. Returns the update when a
  /// newer version exists with an APK for this phone, else null.
  /// On failure returns null and sets [lastCheckError].
  Future<UpdateInfo?> checkForUpdate() async {
    lastCheckError = null;
    try {
      final current = await currentVersion();
      final prefs = await SharedPreferences.getInstance();
      final etag = prefs.getString('updater_etag');
      final cachedJson = prefs.getString('updater_release_json');
      final res = await http
          .get(
            Uri.parse(
              'https://api.github.com/repos/$githubRepo/releases/latest',
            ),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'burak-app',
              if (etag != null) 'If-None-Match': etag,
            },
          )
          .timeout(const Duration(seconds: 15));
      final Map<String, dynamic> data;
      if (res.statusCode == 304 && cachedJson != null) {
        // Nothing changed since the last check — reuse the cached
        // release. A 304 does not count against GitHub's limit.
        data = jsonDecode(cachedJson) as Map<String, dynamic>;
      } else if (res.statusCode == 200) {
        data = jsonDecode(res.body) as Map<String, dynamic>;
        final newEtag = res.headers['etag'];
        if (newEtag != null) {
          await prefs.setString('updater_etag', newEtag);
        }
        await prefs.setString('updater_release_json', res.body);
      } else {
        lastCheckError = res.statusCode == 403
            ? 'GitHub limit for this network is used up right now. Try again in a bit, or switch network (Wi-Fi / mobile data).'
            : 'GitHub returned ${res.statusCode}. Try again.';
        return null;
      }
      final tag = (data['tag_name'] as String? ?? '').trim();
      final version = tag.startsWith('v') ? tag.substring(1) : tag;
      if (version.isEmpty || !_isNewer(version, current)) return null;
      final asset = _pickApkAsset(
        (data['assets'] as List? ?? []).cast<Map<String, dynamic>>(),
        await _supportedAbis(),
      );
      if (asset == null) {
        lastCheckError =
            'Release ${tag.isEmpty ? 'found' : tag} has no APK for this phone.';
        return null;
      }
      return UpdateInfo(
        tag: tag,
        version: version,
        notes: (data['body'] as String? ?? '').trim(),
        downloadUrl: asset['browser_download_url'] as String? ?? '',
        fileName: asset['name'] as String? ?? 'burak-update.apk',
        sizeBytes: (asset['size'] as num?)?.toInt() ?? 0,
      );
    } on TimeoutException {
      lastCheckError =
          'Timed out reaching GitHub. Check your connection and try again.';
      return null;
    } catch (_) {
      lastCheckError ??=
          'Could not reach GitHub. Check your connection and try again.';
      return null;
    }
  }

  /// Auto-check, at most once per app launch. Home calls this; a
  /// second call in the same launch returns null at once.
  Future<UpdateInfo?> checkOncePerLaunch() async {
    if (_checkedThisLaunch) return null;
    _checkedThisLaunch = true;
    return checkForUpdate();
  }

  /// Downloads the APK to the app cache, calling [onProgress] with
  /// 0.0 … 1.0. Returns the file path, or null on failure.
  Future<String?> downloadApk(
    UpdateInfo info,
    void Function(double progress) onProgress,
  ) async {
    final client = http.Client();
    try {
      final dir = await getTemporaryDirectory();
      final path = '${dir.path}/$_apkName';
      final file = File(path);
      if (await file.exists()) await file.delete();
      final req = http.Request('GET', Uri.parse(info.downloadUrl));
      final res = await client
          .send(req)
          .timeout(const Duration(minutes: 10));
      if (res.statusCode != 200) return null;
      final total = res.contentLength ?? info.sizeBytes;
      var received = 0;
      final sink = file.openWrite();
      await for (final chunk in res.stream) {
        received += chunk.length;
        sink.add(chunk);
        if (total > 0) {
          onProgress((received / total).clamp(0.0, 1.0));
        }
      }
      await sink.close();
      onProgress(1);
      return path;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  /// Opens the downloaded APK in the system installer. Returns true
  /// when the installer opened. Android asks once to allow
  /// "Install unknown apps" for burak; the update then installs
  /// over the current app.
  ///
  /// Implemented with a tiny MethodChannel to MainActivity (see
  /// android/.../MainActivity.kt, channel "burak/install") instead
  /// of the open_file_plus plugin: that plugin still uses the old
  /// v1 embedding (`PluginRegistry.Registrar`), which Flutter 3.50
  /// removed — the build failed on it. No plugin needed: the app's
  /// own FileProvider (AndroidManifest + res/xml/filepaths.xml)
  /// shares the APK with the installer.
  static const _installChannel = MethodChannel('burak/install');

  Future<bool> installApk(String path) async {
    try {
      final ok = await _installChannel.invokeMethod<bool>(
        'installApk',
        {'path': path},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<List<String>> _supportedAbis() async {
    try {
      if (!Platform.isAndroid) return const ['arm64-v8a'];
      final info = await DeviceInfoPlugin().androidInfo;
      return info.supportedAbis;
    } catch (_) {
      return const ['arm64-v8a'];
    }
  }

  /// The APK asset for this phone: first asset whose name contains
  /// one of the phone's ABIs (in order), else any .apk asset.
  Map<String, dynamic>? _pickApkAsset(
    List<Map<String, dynamic>> assets,
    List<String> abis,
  ) {
    bool isApk(Map<String, dynamic> a) =>
        ((a['name'] as String? ?? '').endsWith('.apk'));
    Map<String, dynamic>? byAbi(String abi) {
      for (final a in assets) {
        final name = a['name'] as String? ?? '';
        if (isApk(a) && name.contains(abi)) return a;
      }
      return null;
    }

    for (final abi in abis) {
      final hit = byAbi(abi);
      if (hit != null) return hit;
    }
    for (final a in assets) {
      if (isApk(a)) return a;
    }
    return null;
  }

  /// Semantic version compare on the x.y.z core: true when
  /// [latest] is strictly newer than [current]. Build numbers
  /// (+6) are ignored — the tag core is what matters.
  static bool _isNewer(String latest, String current) {
    List<int> parts(String v) => v
        .split('.')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .toList();
    final a = parts(latest);
    final b = parts(current);
    for (var i = 0; i < 3; i++) {
      final x = i < a.length ? a[i] : 0;
      final y = i < b.length ? b[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }
}
