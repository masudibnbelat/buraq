import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// In-app update from GitHub releases — no Play Store, no manual
/// download. The flow, exactly like Moan's updater:
///   1. Find the latest release WITHOUT the GitHub API: GET
///      github.com/<repo>/releases/latest with redirects off — the
///      302 `location` header contains the tag (…/tag/vX.Y.Z). The
///      API (60 unauthenticated req/hour per IP) is unusable on
///      shared Bangladeshi mobile/Wi-Fi CGNAT, where strangers burn
///      the quota — the redirect endpoint has no such quota.
///   2. The APK download URL comes from the release itself: the
///      tag endpoint is asked ONCE (only when the redirect found a
///      newer tag) for the real asset list, and this phone's ABI
///      asset is picked from it. If that one API call fails
///      (rate limit), the URL is built by the release convention
///      instead (assets are named buraq-<tag>-<abi>.apk since
///      v1.2.8 — the old signal-flutter-frontend-<tag>-<abi>.apk
///      name was renamed then), so the download still works with
///      no API at all.
///   3. Download it with a progress bar, then open it in the
///      system installer. Android asks once to allow "Install
///      unknown apps" for Buraq (system rule for sideloaded apps);
///      after that the update installs over the current app and all
///      chats, login and settings stay as they are.
///
/// The GitHub API is used twice, sparingly: once to resolve the real
/// asset for a tag the redirect already proved is newer, and as a
/// fallback for a manual check (Update screen) when the redirect
/// gives no tag — and a 403 there reports a friendly rate-limit
/// line, never a raw error.
/// Auto-checks run at most once per 24h and fail silently.
///
/// A failed check (offline, GitHub down, rate limit) returns null
/// AND sets [lastCheckError] — the Update screen shows that reason
/// instead of lying "You are up to date". The silent auto-check on
/// launch still stays silent (it only shows a dialog when an update
/// really exists).
///
/// A check that finds NO release published at all (GitHub answers
/// 404 — no releases exist yet) is NOT a failure: it sets
/// [lastCheckNoRelease] and leaves [lastCheckError] null, so the
/// Update screen can show a calm "No update published yet" state
/// instead of a scary red error.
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

  /// Asset file name, e.g. buraq-v1.3.0-arm64-v8a.apk.
  final String fileName;

  /// Asset size in bytes (0 when GitHub does not report it).
  final int sizeBytes;
}

class AppUpdater {
  AppUpdater._();
  static final AppUpdater instance = AppUpdater._();

  /// The releases repo. NOTE (v1.1.9): this was 'masudibnbelat/burak'
  /// (with a K) — that repo does not exist, GitHub answers 404 for
  /// it, so the updater could never find anything. The real repo is
  /// 'masudibnbelat/buraq' (with a Q): public, latest release
  /// v1.3.0, assets named buraq-<tag>-<abi>.apk (renamed from
  /// signal-flutter-frontend-<tag>-<abi>.apk in v1.2.8).
  static const githubRepo = 'masudibnbelat/buraq';

  static const _apkName = 'buraq-update.apk';

  /// Last auto-check epoch ms — auto-checks run at most once per
  /// 24h (manual checks ignore this key).
  static const _lastAutoCheckKey = 'updater_last_auto_check_ms';

  /// Version the user skipped on entry ("Skip update", v1.4.7) —
  /// the auto-show does not nag again for this version. A newer
  /// version still shows. Explicit opens from Settings ignore this.
  static const _skippedVersionKey = 'skipped_update_version_v1';

  bool _checkedThisLaunch = false;

  /// True when the user already skipped this exact version on
  /// entry — the auto-show stays quiet for it.
  Future<bool> isVersionSkipped(String version) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_skippedVersionKey) == version;
    } catch (_) {
      return false;
    }
  }

  /// Remember a skipped version (see [isVersionSkipped]).
  Future<void> markVersionSkipped(String version) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_skippedVersionKey, version);
    } catch (_) {
      // Skipping is a nicety — never fail the update flow for it.
    }
  }

  String? _currentVersion;

  /// Why the last check failed (null when it succeeded, even when
  /// there is no newer version). The Update screen shows this.
  String? lastCheckError;

  /// True when the last check found that NO release is published on
  /// GitHub yet (redirect and/or API answered 404). Not an error —
  /// the Update screen shows "No update published yet" for this.
  bool lastCheckNoRelease = false;

  /// Latest release version the last check actually SAW (v1.1.22),
  /// even when it is NOT newer than the installed one. The old
  /// code returned null for "up to date" without exposing the tag,
  /// so the sheet showed Latest "—" while claiming up-to-date.
  /// Set whenever a tag is resolved; cleared at the start of a
  /// check. Null means the latest version is genuinely unknown
  /// (check failed or no release) — never claim up-to-date then.
  String? lastKnownLatestVersion;

  /// Installed version, e.g. 1.0.4 (from pubspec.yaml, no +build).
  Future<String> currentVersion() async {
    _currentVersion ??= (await PackageInfo.fromPlatform()).version;
    return _currentVersion!;
  }

  /// Ask GitHub for the latest release. Returns the update when a
  /// newer version exists with an APK for this phone, else null.
  /// On failure returns null and sets [lastCheckError].
  /// Manual check (Update screen) — NOT throttled.
  Future<UpdateInfo?> checkForUpdate() async {
    lastCheckError = null;
    lastCheckNoRelease = false;
    lastKnownLatestVersion = null;
    try {
      final current = await currentVersion();
      // Quota-free path first: the /releases/latest redirect.
      final tag = await _latestTagViaRedirect();
      if (tag != null && tag.isNotEmpty) {
        final version = tag.startsWith('v') ? tag.substring(1) : tag;
        lastKnownLatestVersion = version;
        if (!_isNewer(version, current)) return null;
        // A newer tag exists — resolve the real asset for this
        // phone from the tag endpoint (one API call, only now that
        // an update is known to exist). If that call fails, the
        // conventional URL is used instead — the update still works.
        return await _updateInfoForNewTag(tag, version);
      }
      // The redirect said 404 (no release published at all) — the
      // API would answer the same 404, so skip it. lastCheckError
      // stays null: this is the calm no-release state, not a failure.
      if (lastCheckNoRelease) return null;
      // No tag from the redirect (GitHub changed the redirect) —
      // fall back to the API, once.
      return await _checkForUpdateViaApi(current);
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

  /// Latest release tag via the quota-free redirect:
  /// GET https://github.com/<repo>/releases/latest with redirects
  /// off returns 302 with `location: .../releases/tag/vX.Y.Z`.
  /// Returns null when there is no redirect (no releases) or the
  /// tag cannot be read. No api.github.com call happens here.
  /// A 404 means no release is published at all — it sets
  /// [lastCheckNoRelease] so the Update screen can say so plainly
  /// instead of showing a generic failure.
  Future<String?> _latestTagViaRedirect() async {
    final client = http.Client();
    try {
      final req = http.Request(
        'GET',
        Uri.parse('https://github.com/$githubRepo/releases/latest'),
      );
      req.followRedirects = false;
      req.headers['User-Agent'] = 'buraq-app';
      final res = await client.send(req).timeout(const Duration(seconds: 15));
      // Drain the (empty) body so the connection can be reused.
      await res.stream.drain();
      if (res.statusCode == 404) {
        lastCheckNoRelease = true;
        return null;
      }
      final location = res.headers['location'] ?? '';
      if (location.isEmpty) return null;
      final marker = '/tag/';
      final i = location.indexOf(marker);
      if (i < 0) return null;
      final tag = location.substring(i + marker.length).trim();
      return tag.isEmpty ? null : tag;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  /// Update info for a newer tag: first ask the tag endpoint for
  /// the real asset list (one API call — only now that an update is
  /// known to exist, so the quota is never burned on a launch with
  /// no update). The asset's own browser_download_url is exact even
  /// if the naming convention ever changes. ANY failure here falls
  /// back to the conventional URL — never an error, never a 403
  /// shown to the user, because the constructed URL still works.
  Future<UpdateInfo> _updateInfoForNewTag(String tag, String version) async {
    try {
      final res = await http
          .get(
            Uri.parse(
              'https://api.github.com/repos/$githubRepo/releases/tags/$tag',
            ),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'buraq-app',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final asset = _pickApkAsset(
          (data['assets'] as List? ?? []).cast<Map<String, dynamic>>(),
          await _supportedAbis(),
        );
        if (asset != null) {
          final url = asset['browser_download_url'] as String? ?? '';
          if (url.isNotEmpty) {
            return UpdateInfo(
              tag: tag,
              version: version,
              notes: (data['body'] as String? ?? '').trim(),
              downloadUrl: url,
              fileName: asset['name'] as String? ?? 'buraq-update.apk',
              sizeBytes: (asset['size'] as num?)?.toInt() ?? 0,
            );
          }
        }
      }
    } catch (_) {
      // Fall through to the conventional URL below.
    }
    return _updateInfoForTag(tag, version);
  }

  /// APK download URL by the release convention: releases publish
  /// assets named buraq-<tag>-<abi>.apk (tag keeps its leading v,
  /// e.g. buraq-v1.3.0-arm64-v8a.apk). No API needed.
  /// BUG (v1.3.0): this used the old signal-flutter-frontend-
  /// name, renamed in v1.2.8 — when the API call was rate-limited
  /// the fallback URL 404'd and the update showed "Download
  /// failed" even though the connection was fine.
  Future<UpdateInfo> _updateInfoForTag(String tag, String version) async {
    final abis = await _supportedAbis();
    final abi = abis.isNotEmpty ? abis.first : 'arm64-v8a';
    final fileName = 'buraq-$tag-$abi.apk';
    return UpdateInfo(
      tag: tag,
      version: version,
      notes: '',
      downloadUrl:
          'https://github.com/$githubRepo/releases/download/$tag/$fileName',
      fileName: fileName,
      sizeBytes: 0,
    );
  }

  /// GitHub API fallback, used ONLY by a manual check when the
  /// redirect gave no tag. Kept because it also returns release
  /// notes + exact asset sizes. A 403 here is the shared-network
  /// rate limit — reported in plain words, never as a raw 403.
  Future<UpdateInfo?> _checkForUpdateViaApi(String current) async {
    final prefs = await SharedPreferences.getInstance();
    final etag = prefs.getString('updater_etag');
    final cachedJson = prefs.getString('updater_release_json');
    final res = await http
        .get(
          Uri.parse('https://api.github.com/repos/$githubRepo/releases/latest'),
          headers: {
            'Accept': 'application/vnd.github+json',
            'User-Agent': 'buraq-app',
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
      // 404 here too: no release exists at all — the calm
      // no-release state, not an error.
      if (res.statusCode == 404) {
        lastCheckNoRelease = true;
        return null;
      }
      lastCheckError = res.statusCode == 403 || res.statusCode == 429
          ? "GitHub's update check is rate-limited on this network right now. Try again later or switch network — your chats are unaffected."
          : 'GitHub returned ${res.statusCode}. Try again.';
      return null;
    }
    final tag = (data['tag_name'] as String? ?? '').trim();
    final version = tag.startsWith('v') ? tag.substring(1) : tag;
    if (version.isNotEmpty) lastKnownLatestVersion = version;
    if (version.isEmpty || !_isNewer(version, current)) return null;
    final asset = _pickApkAsset(
      (data['assets'] as List? ?? []).cast<Map<String, dynamic>>(),
      await _supportedAbis(),
    );
    if (asset == null) {
      // API listed no usable asset — fall back to the conventional
      // download URL for this phone's ABI.
      return _updateInfoForTag(tag, version);
    }
    return UpdateInfo(
      tag: tag,
      version: version,
      notes: (data['body'] as String? ?? '').trim(),
      downloadUrl: asset['browser_download_url'] as String? ?? '',
      fileName: asset['name'] as String? ?? 'buraq-update.apk',
      sizeBytes: (asset['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// Auto-check, at most once per app launch AND at most once per
  /// 24h. Home calls this; a second call in the same launch returns
  /// null at once. Failures are SILENT here — lastCheckError is
  /// cleared so a rate-limited network never shows a scary error
  /// on launch. Use [checkForUpdate] for a manual check.
  Future<UpdateInfo?> checkOncePerLaunch() async {
    if (_checkedThisLaunch) return null;
    _checkedThisLaunch = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt(_lastAutoCheckKey) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - last < const Duration(hours: 24).inMilliseconds) {
        return null;
      }
      await prefs.setInt(_lastAutoCheckKey, now);
    } catch (_) {
      // Prefs unavailable — still try once rather than blocking.
    }
    try {
      return await checkForUpdate();
    } catch (_) {
      return null;
    } finally {
      // Auto path never surfaces an error.
      lastCheckError = null;
    }
  }

  /// Downloads the APK to the app cache, calling [onProgress] with
  /// (receivedBytes, totalBytes, bytesPerSecond). Returns the file
  /// path, or null on failure.
  ///
  /// v1.6.13 — why the old download was so slow while the same
  /// file downloaded fast from the browser (same phone, same
  /// network). Evidence is in the old code, not a guess:
  ///   1. [onProgress] fired for EVERY chunk from `res.stream`
  ///      and the Update screen did a full setState dialog
  ///      rebuild per call. Dart's HttpClient yields chunks as
  ///      small as one TCP segment (~1.4–16 KB on mobile data),
  ///      so a ~20 MB APK meant thousands of rebuilds — and the
  ///      `await for` loop cannot pull the next chunk while the
  ///      UI thread is rebuilding, so the socket stalled between
  ///      chunks. The browser does no per-chunk UI work.
  ///   2. One sequential stream = one TCP congestion window on a
  ///      lossy mobile link; the browser parallelises large
  ///      downloads. Now 4 concurrent Range segments (only when
  ///      the server advertises Accept-Ranges) — same file, same
  ///      CDN, 4 connections.
  ///   3. The download URL (github.com/.../releases/download/...)
  ///      302-redirects to objects.githubusercontent.com; the
  ///      final CDN host is now resolved once up front instead
  ///      of per request.
  ///   4. Writes are batched to 256 KB blocks instead of one
  ///      sink.add per network chunk.
  /// Progress is throttled to ~4/sec (+ once at the end) and
  /// carries a live bytes/sec speed for the screen's readout.
  /// The file is verified complete (byte count == expected size)
  /// before the path is returned; a short file returns null so
  /// the user retries instead of installing a truncated APK.
  /// Installer flow unchanged.
  Future<String?> downloadApk(
    UpdateInfo info,
    void Function(int receivedBytes, int totalBytes, double bytesPerSecond)
        onProgress,
  ) async {
    final client = http.Client();
    try {
      final dir = await getTemporaryDirectory();
      final path = '${dir.path}/$_apkName';
      final file = File(path);
      if (await file.exists()) await file.delete();

      // Resolve the redirect chain once (github.com download URL
      // 302s to objects.githubusercontent.com) and learn the real
      // size + whether Range requests are supported.
      final probe = await _probeUrl(client, info.downloadUrl);
      final total =
          probe.contentLength > 0 ? probe.contentLength : info.sizeBytes;

      // Shared progress state: throttled to ~4 reports/sec so the
      // screen rebuilds a few times a second, not per chunk.
      final startedAt = DateTime.now();
      var received = 0;
      var lastReportAt = startedAt;
      var lastReportedBytes = 0;
      var speedEma = 0.0;
      void report({bool finalReport = false}) {
        final now = DateTime.now();
        final elapsedMs = now.difference(lastReportAt).inMilliseconds;
        if (!finalReport && elapsedMs < 250) return;
        final deltaBytes = received - lastReportedBytes;
        final instant =
            elapsedMs > 0 ? deltaBytes / (elapsedMs / 1000) : 0.0;
        speedEma =
            speedEma == 0 ? instant : speedEma * 0.6 + instant * 0.4;
        lastReportAt = now;
        lastReportedBytes = received;
        final elapsedSec =
            now.difference(startedAt).inMilliseconds / 1000;
        final speed = finalReport
            ? (elapsedSec > 0 ? received / elapsedSec : speedEma)
            : speedEma;
        // total 0 mid-download = size unknown: the screen shows
        // MB downloaded + speed without a %. On completion the
        // total is reported as received so progress reads 100%.
        onProgress(
          received,
          total > 0 ? total : (finalReport ? received : 0),
          speed,
        );
      }

      void onBytes(int n) {
        received += n;
        report();
      }

      // 4-way parallel segments when the server supports ranges
      // and the file is big enough to be worth splitting. Any
      // failure falls through to the single-stream download.
      var ok = false;
      if (probe.acceptsRanges && total >= 8 * 1024 * 1024) {
        ok = await _downloadInSegments(
          client,
          probe.url,
          total,
          path,
          onBytes,
        );
      }
      if (!ok) {
        // Fresh single-stream attempt (same as the old path, but
        // with batched writes + throttled progress + direct CDN
        // URL + size verification).
        received = 0;
        lastReportedBytes = 0;
        lastReportAt = DateTime.now();
        speedEma = 0.0;
        if (await file.exists()) await file.delete();
        ok = await _downloadSingle(client, probe.url, total, file, onBytes);
      }
      if (!ok) return null;
      // Verify: never hand the installer a truncated file.
      if (total > 0 && await file.length() != total) {
        try {
          await file.delete();
        } catch (_) {}
        return null;
      }
      report(finalReport: true);
      return path;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  /// Result of probing a download URL: the final URL after
  /// following redirects, its content length (-1 when unknown)
  /// and whether it accepts Range requests.
  static const _probeTimeout = Duration(seconds: 15);

  Future<_UrlProbe> _probeUrl(http.Client client, String url) async {
    var current = Uri.parse(url);
    var contentLength = -1;
    var acceptsRanges = false;
    for (var hop = 0; hop < 6; hop++) {
      try {
        final req = http.Request('HEAD', current);
        req.followRedirects = false;
        req.headers['User-Agent'] = 'buraq-app';
        final res = await client.send(req).timeout(_probeTimeout);
        await res.stream.drain();
        if (res.statusCode >= 300 && res.statusCode < 400) {
          final location = res.headers['location'];
          if (location == null || location.isEmpty) break;
          current = current.resolveUri(Uri.parse(location));
          continue;
        }
        if (res.statusCode == 200) {
          contentLength = res.contentLength ?? -1;
          acceptsRanges =
              (res.headers['accept-ranges'] ?? '').contains('bytes');
        }
        break;
      } catch (_) {
        break;
      }
    }
    return _UrlProbe(current, contentLength, acceptsRanges);
  }

  /// Downloads [total] bytes from [url] in 4 concurrent Range
  /// segments into part files, then joins them into [targetPath]
  /// in order. Returns true only when every segment delivered
  /// exactly its byte count and the joined file is [total] bytes.
  /// Any failure returns false — the caller retries with the
  /// single-stream download, so a server without Range support
  /// (or a flaky segment) still updates, just slower.
  Future<bool> _downloadInSegments(
    http.Client client,
    Uri url,
    int total,
    String targetPath,
    void Function(int bytes) onBytes,
  ) async {
    const segments = 4;
    final partPaths = <String>[];
    try {
      final segSize = total ~/ segments;
      final jobs = <Future<bool>>[];
      for (var i = 0; i < segments; i++) {
        final start = i * segSize;
        final end = i == segments - 1 ? total - 1 : (i + 1) * segSize - 1;
        final partPath = '$targetPath.part$i';
        partPaths.add(partPath);
        jobs.add(_downloadSegment(client, url, start, end, partPath, onBytes));
      }
      final results = await Future.wait(jobs);
      if (results.any((ok) => !ok)) return false;
      final out = File(targetPath).openWrite();
      try {
        for (final partPath in partPaths) {
          await out.addStream(File(partPath).openRead());
        }
      } finally {
        await out.close();
      }
      return await File(targetPath).length() == total;
    } catch (_) {
      return false;
    } finally {
      for (final partPath in partPaths) {
        try {
          await File(partPath).delete();
        } catch (_) {}
      }
    }
  }

  /// One Range segment: GET [url] with `Range: bytes=start-end`,
  /// expecting 206, writing to [partPath] in 256 KB batches.
  /// Returns true only when exactly (end - start + 1) bytes
  /// arrived and were written.
  Future<bool> _downloadSegment(
    http.Client client,
    Uri url,
    int start,
    int end,
    String partPath,
    void Function(int bytes) onBytes,
  ) async {
    final file = File(partPath);
    if (await file.exists()) await file.delete();
    final req = http.Request('GET', url);
    req.headers['User-Agent'] = 'buraq-app';
    req.headers['Range'] = 'bytes=$start-$end';
    final res = await client.send(req).timeout(const Duration(minutes: 10));
    if (res.statusCode != 206) {
      await res.stream.drain();
      return false;
    }
    final expected = end - start + 1;
    var written = 0;
    final sink = file.openWrite();
    final buffer = BytesBuilder();
    try {
      await for (final chunk in res.stream) {
        buffer.add(chunk);
        written += chunk.length;
        onBytes(chunk.length);
        if (buffer.length >= 256 * 1024) {
          sink.add(buffer.takeBytes());
        }
      }
      if (buffer.isNotEmpty) sink.add(buffer.takeBytes());
    } finally {
      await sink.close();
    }
    return written == expected && await file.length() == expected;
  }

  /// Single sequential download (the old path, kept as the
  /// fallback when ranges are unsupported or a segment fails):
  /// GET [url], batched 256 KB writes, throttled progress via
  /// [onBytes]. Returns true only when the expected byte count
  /// arrived (or the size was unknown, in which case the caller
  /// still verifies the final file size when it knows it).
  Future<bool> _downloadSingle(
    http.Client client,
    Uri url,
    int total,
    File file,
    void Function(int bytes) onBytes,
  ) async {
    final req = http.Request('GET', url);
    req.headers['User-Agent'] = 'buraq-app';
    final res = await client.send(req).timeout(const Duration(minutes: 10));
    if (res.statusCode != 200) {
      await res.stream.drain();
      return false;
    }
    final expected = res.contentLength ?? total;
    var received = 0;
    final sink = file.openWrite();
    final buffer = BytesBuilder();
    try {
      await for (final chunk in res.stream) {
        buffer.add(chunk);
        received += chunk.length;
        onBytes(chunk.length);
        if (buffer.length >= 256 * 1024) {
          sink.add(buffer.takeBytes());
        }
      }
      if (buffer.isNotEmpty) sink.add(buffer.takeBytes());
    } finally {
      await sink.close();
    }
    return expected <= 0 || received == expected;
  }

  /// Opens the downloaded APK in the system installer. Returns true
  /// when the installer opened. Android asks once to allow
  /// "Install unknown apps" for Buraq; the update then installs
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
      final ok = await _installChannel.invokeMethod<bool>('installApk', {
        'path': path,
      });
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
    List<int> parts(String v) =>
        v.split('.').map((e) => int.tryParse(e.trim()) ?? 0).toList();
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

/// Result of probing a download URL (v1.6.13): the final URL
/// after following redirects, its content length (-1 when
/// unknown) and whether it accepts Range requests.
class _UrlProbe {
  const _UrlProbe(this.url, this.contentLength, this.acceptsRanges);
  final Uri url;
  final int contentLength;
  final bool acceptsRanges;
}
