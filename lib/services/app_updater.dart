import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'call_service.dart';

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
///      instead (assets are named tabut-<tag>-<abi>.apk since
///      the v1.7.0 Tabut rename — the old buraq-<tag>-<abi>.apk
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
/// Auto-checks run on EVERY app launch (v1.6.10 — the old 24h
/// throttle is gone: it stamped the check time in the morning,
/// before a release was published, and then swallowed every
/// later launch that day, so a release published mid-day was
/// never discovered and its download never started. The check
/// itself is the quota-free redirect endpoint, so checking per
/// launch is cheap) and fail silently.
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

  /// Asset file name, e.g. tabut-v1.8.4-arm64-v8a.apk.
  final String fileName;

  /// Asset size in bytes (0 when GitHub does not report it).
  final int sizeBytes;
}

class AppUpdater {
  AppUpdater._();
  static final AppUpdater instance = AppUpdater._();

  /// The releases repo. NOTE (v1.1.9): this was 'masudibnbelat/burak'
  /// (with a K) — that repo does not exist, GitHub answers 404 for
  /// it, so the updater could never find anything. The real repo was
  /// 'masudibnbelat/buraq' (with a Q): public, assets named
  /// buraq-<tag>-<abi>.apk (renamed from
  /// signal-flutter-frontend-<tag>-<abi>.apk in v1.2.8).
  /// NOTE (v1.7.7): the user renamed the repo on GitHub 2026-12-04,
  /// buraq -> tabut. GitHub 301-redirects the old name, so old apps
  /// still find updates (via the API fallback), but the redirect is
  /// not permanent — if anyone re-creates a repo at the old name it
  /// breaks. So the updater now points at the real name.
  /// NOTE (v1.8.6): the Tabut rename ALSO renamed the release
  /// assets: tabut-<tag>-<abi>.apk (was buraq-<tag>-<abi>.apk).
  /// Package stays com.buraq.app, server host stays the same —
  /// only the asset name changed, and the fallback URL in
  /// _updateInfoForTag was not updated with it (the v1.8.6 bug).
  static const githubRepo = 'masudibnbelat/tabut';

  static const _apkName = 'tabut-update.apk';

  /// Version the user skipped on entry ("Skip update", v1.4.7) —
  /// the auto-show does not nag again for this version. A newer
  /// version still shows. Explicit opens from Settings ignore this.
  static const _skippedVersionKey = 'skipped_update_version_v1';

  /// Background download (v1.6.7): a completed download is
  /// remembered in SharedPreferences (version + file + byte
  /// count) so a dismissed modal, a navigation away, or an app
  /// restart still offers Install — never a stale/partial file:
  /// the byte count must match before it is offered.
  static const _bgVersionKey = 'updater_bg_version';
  static const _bgPathKey = 'updater_bg_path';
  static const _bgTotalKey = 'updater_bg_total_bytes';
  static const _bgSizeKey = 'updater_bg_size_bytes';
  static const _bgFileKey = 'updater_bg_filename';

  /// A background download that FAILED (v1.6.7): its version is
  /// remembered so the next app launch retries it at once.
  static const _bgFailedVersionKey = 'updater_bg_failed_version';

  // --- Background-download state (v1.6.7) -----------------------
  // The update dialog + Home read this, never a second download.
  // [downloadChanged] bumps on every progress/state change; the
  // dialog listens to it and mirrors these fields live.

  /// The release currently downloading / downloaded in the
  /// background, null when nothing is.
  UpdateInfo? backgroundUpdate;

  /// 0..1 progress of the background download.
  double backgroundProgress = 0;

  /// Bytes received / total, live speed (bytes/sec).
  int backgroundReceived = 0;
  int backgroundTotal = 0;
  double backgroundSpeed = 0;

  /// Local APK path once the background download finished AND
  /// verified (byte count == expected size). Null otherwise.
  String? backgroundDownloadedPath;

  /// Plain-language failure of the background download, if any.
  String? backgroundError;

  /// Bumped on every background-download progress/state change.
  final ValueNotifier<int> downloadChanged = ValueNotifier<int>(0);

  bool _bgDownloading = false;
  Future<void>? _bgFuture;

  /// True while a background download is running.
  bool get isBackgroundDownloading => _bgDownloading;

  void _notifyDownloadChanged() => downloadChanged.value++;

  /// Screen wakelock for the download + install (v1.6.7): the
  /// screen must not lock while an update is downloading — the
  /// user asked for this explicitly. Held only by the updater;
  /// released when the download finishes/fails, or when the
  /// installer opens (see [installApk]).
  bool _wakelockHeld = false;

  Future<void> _holdWakelock() async {
    if (_wakelockHeld) return;
    _wakelockHeld = true;
    try {
      await WakelockPlus.enable();
    } catch (_) {
      // The download still works with the screen off — the
      // wakelock is a nicety, never a failure.
    }
  }

  Future<void> _releaseWakelock() async {
    if (!_wakelockHeld) return;
    _wakelockHeld = false;
    // Never steal the call's wakelock: if a call is live, the
    // screen must stay on for the call — CallService owns the
    // wakelock then and releases it when the call ends.
    try {
      final s = CallService.instance.status.value;
      if (s == CallStatus.calling ||
          s == CallStatus.connected ||
          s == CallStatus.incoming) {
        return;
      }
    } catch (_) {}
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  /// Start downloading [info] in the background (v1.6.7): silent,
  /// no dialog, no toast — Home calls this as soon as an update
  /// is found. Safe to call twice: a download already running
  /// for the same version is joined, never duplicated; an already
  /// verified download for this version returns at once. The
  /// caller does NOT await this (Home fires and forgets); the
  /// dialog + Home observe [downloadChanged]. Completes by
  /// setting [backgroundDownloadedPath] (verified) or
  /// [backgroundError]. The wakelock is held for the whole
  /// download and released in [_runBackgroundDownload].
  Future<void> startBackgroundDownload(UpdateInfo info) async {
    if (backgroundDownloadedPath != null &&
        backgroundUpdate?.version == info.version) {
      final f = File(backgroundDownloadedPath!);
      if (await f.exists()) {
        final total = backgroundTotal > 0 ? backgroundTotal : info.sizeBytes;
        if (total <= 0 || await f.length() == total) return;
      }
      backgroundDownloadedPath = null;
    }
    if (_bgDownloading) {
      if (backgroundUpdate?.version == info.version && _bgFuture != null) {
        await _bgFuture;
      }
      // A different version is downloading — leave it alone.
      return;
    }
    _bgDownloading = true;
    backgroundUpdate = info;
    backgroundDownloadedPath = null;
    backgroundError = null;
    backgroundReceived = 0;
    backgroundTotal = info.sizeBytes;
    backgroundProgress = 0;
    backgroundSpeed = 0;
    _notifyDownloadChanged();
    await _holdWakelock();
    _bgFuture = _runBackgroundDownload(info);
    try {
      await _bgFuture;
    } finally {
      _bgDownloading = false;
      _bgFuture = null;
    }
  }

  Future<void> _runBackgroundDownload(UpdateInfo info) async {
    try {
      final path = await downloadApk(info, (received, total, speed) {
        backgroundReceived = received;
        backgroundTotal = total;
        backgroundProgress = total > 0 ? (received / total).clamp(0.0, 1.0) : 0;
        backgroundSpeed = speed;
        _notifyDownloadChanged();
      });
      if (path == null) {
        backgroundError =
            'Download failed. Check your connection and try again.';
        await _saveFailedVersion(info.version);
      } else {
        backgroundDownloadedPath = path;
        backgroundProgress = 1.0;
        if (backgroundTotal > 0) backgroundReceived = backgroundTotal;
        await _clearFailedVersion();
        await _saveCompletedPrefs(info, path);
      }
    } catch (_) {
      backgroundError ??=
          'Download failed. Check your connection and try again.';
      await _saveFailedVersion(info.version);
    } finally {
      await _releaseWakelock();
      _notifyDownloadChanged();
    }
  }

  /// A completed download remembered from an earlier run (v1.6.7):
  /// returns the UpdateInfo when the saved file is still there,
  /// still for a NEWER version than installed, and its byte count
  /// still matches — otherwise clears the stale record and
  /// returns null. Also mirrors the result into the in-memory
  /// fields so the dialog shows Install at once. The download URL
  /// is empty — nothing is downloaded again; only Install uses it.
  Future<UpdateInfo?> pendingCompletedUpdate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final version = prefs.getString(_bgVersionKey);
      final path = prefs.getString(_bgPathKey);
      final total = prefs.getInt(_bgTotalKey) ?? 0;
      if (version == null || version.isEmpty || path == null || path.isEmpty) {
        return null;
      }
      final current = await currentVersion();
      if (!_isNewer(version, current)) {
        await _clearCompletedPrefs();
        return null;
      }
      final file = File(path);
      if (!await file.exists()) {
        await _clearCompletedPrefs();
        return null;
      }
      if (total > 0 && await file.length() != total) {
        await _clearCompletedPrefs();
        return null;
      }
      final info = UpdateInfo(
        tag: 'v$version',
        version: version,
        notes: '',
        downloadUrl: '',
        fileName: prefs.getString(_bgFileKey) ?? 'tabut-update.apk',
        sizeBytes: prefs.getInt(_bgSizeKey) ?? total,
      );
      backgroundUpdate = info;
      backgroundDownloadedPath = path;
      backgroundTotal = total;
      backgroundReceived = total;
      backgroundProgress = 1.0;
      backgroundError = null;
      return info;
    } catch (_) {
      return null;
    }
  }

  /// Verified local path for [info]'s completed download, or null
  /// (not downloaded, or stale/partial — never offered). Checks
  /// the in-memory download first, then the persisted record.
  Future<String?> completedPathFor(UpdateInfo info) async {
    if (backgroundUpdate?.version == info.version &&
        backgroundDownloadedPath != null) {
      final f = File(backgroundDownloadedPath!);
      if (await f.exists()) {
        final total = backgroundTotal > 0 ? backgroundTotal : info.sizeBytes;
        if (total <= 0 || await f.length() == total) {
          return backgroundDownloadedPath;
        }
      }
      backgroundDownloadedPath = null;
    }
    final pending = await pendingCompletedUpdate();
    if (pending != null && pending.version == info.version) {
      return backgroundDownloadedPath;
    }
    return null;
  }

  /// Version of a background download that failed on an earlier
  /// run (v1.6.7), or null. Home retries it on the next launch.
  Future<String?> failedBackgroundVersion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getString(_bgFailedVersionKey);
      return (v == null || v.isEmpty) ? null : v;
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveFailedVersion(String version) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_bgFailedVersionKey, version);
    } catch (_) {}
  }

  Future<void> _clearFailedVersion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_bgFailedVersionKey);
    } catch (_) {}
  }

  Future<void> _saveCompletedPrefs(UpdateInfo info, String path) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_bgVersionKey, info.version);
      await prefs.setString(_bgPathKey, path);
      await prefs.setInt(_bgTotalKey, backgroundTotal);
      await prefs.setInt(_bgSizeKey, info.sizeBytes);
      await prefs.setString(_bgFileKey, info.fileName);
    } catch (_) {}
  }

  Future<void> _clearCompletedPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_bgVersionKey);
      await prefs.remove(_bgPathKey);
      await prefs.remove(_bgTotalKey);
      await prefs.remove(_bgSizeKey);
      await prefs.remove(_bgFileKey);
    } catch (_) {}
  }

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
      req.headers['User-Agent'] = 'tabut-app';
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
              'User-Agent': 'tabut-app',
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
              fileName: asset['name'] as String? ?? 'tabut-update.apk',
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
  /// assets named tabut-<tag>-<abi>.apk (tag keeps its leading v,
  /// e.g. tabut-v1.8.4-arm64-v8a.apk). No API needed.
  /// BUG (v1.3.0, AGAIN v1.8.6): this used the old
  /// signal-flutter-frontend- name, renamed in v1.2.8 — when the
  /// API call was rate-limited the fallback URL 404'd and the
  /// update showed "Download failed" even though the connection
  /// was fine. The SAME bug came back with the Tabut rename
  /// (v1.7.0): the assets became tabut-<tag>-<abi>.apk but this
  /// fallback still built buraq-<tag>-<abi>.apk — so whenever
  /// the GitHub API call failed (rate-limited on shared mobile
  /// data, which is common) BOTH the auto-download and the
  /// manual download 404'd and nothing downloaded at all
  /// (seen on v1.8.3 → v1.8.4, 2026-12-04). The fallback name
  /// MUST match the release-asset name.
  Future<UpdateInfo> _updateInfoForTag(String tag, String version) async {
    final abis = await _supportedAbis();
    final abi = abis.isNotEmpty ? abis.first : 'arm64-v8a';
    final fileName = 'tabut-$tag-$abi.apk';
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
            'User-Agent': 'tabut-app',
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
      fileName: asset['name'] as String? ?? 'tabut-update.apk',
      sizeBytes: (asset['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// Auto-check, at most once per app launch (v1.6.10 — the old
  /// 24h throttle is REMOVED: it stamped the check time on the
  /// first launch of the day and then returned null for every
  /// later launch, so a release published mid-day was never
  /// discovered and its background download never started — the
  /// exact bug the user reported on 2026-12-04 with v1.6.7
  /// installed and v1.6.8 already published. The check is the
  /// quota-free redirect endpoint, so checking on every launch
  /// is cheap). Home calls this; a second call in the same
  /// launch returns null at once — see [resetLaunchCheck],
  /// which a real backgrounding clears so a warm resume can
  /// check again. Failures are SILENT here — lastCheckError is
  /// cleared so a rate-limited network never shows a scary error
  /// on launch. Use [checkForUpdate] for a manual check.
  Future<UpdateInfo?> checkOncePerLaunch() async {
    if (_checkedThisLaunch) return null;
    _checkedThisLaunch = true;
    try {
      return await checkForUpdate();
    } catch (_) {
      return null;
    } finally {
      // Auto path never surfaces an error.
      lastCheckError = null;
    }
  }

  /// Clear the once-per-launch guard (v1.6.10): called when the
  /// app was REALLY backgrounded (paused/hidden), so the warm
  /// resume re-check in Home is not swallowed by the guard the
  /// cold launch already set. Never called for in-app resumes
  /// (permission dialog, picker, call return) — those are not a
  /// new launch and must not re-check.
  void resetLaunchCheck() {
    _checkedThisLaunch = false;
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
      final total = probe.contentLength > 0
          ? probe.contentLength
          : info.sizeBytes;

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
        final instant = elapsedMs > 0 ? deltaBytes / (elapsedMs / 1000) : 0.0;
        speedEma = speedEma == 0 ? instant : speedEma * 0.6 + instant * 0.4;
        lastReportAt = now;
        lastReportedBytes = received;
        final elapsedSec = now.difference(startedAt).inMilliseconds / 1000;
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
        ok = await _downloadInSegments(client, probe.url, total, path, onBytes);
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

  /// Stall watchdog (v1.8.3): `client.send().timeout()` only
  /// bounds waiting for the response HEADERS — the body stream
  /// after that has no timeout at all. On flaky mobile data a
  /// connection can stall mid-download (no chunks, no error, no
  /// close) and `await for` hangs FOREVER: progress stays 0%,
  /// no error ever appears, the install dialog never comes
  /// (seen on v1.8.0 → v1.8.2, 44 MB at 0 B/s). A stream that
  /// delivers nothing for this long is dead — abort it, so the
  /// caller falls back / fails fast with a visible error and a
  /// retry instead of hanging. 30 s is far above any healthy
  /// chunk gap even on slow mobile data (a chunk lands every
  /// second or two at 26 KB/s).
  static const _streamStallTimeout = Duration(seconds: 30);

  Future<_UrlProbe> _probeUrl(http.Client client, String url) async {
    var current = Uri.parse(url);
    var contentLength = -1;
    var acceptsRanges = false;
    for (var hop = 0; hop < 6; hop++) {
      try {
        final req = http.Request('HEAD', current);
        req.followRedirects = false;
        req.headers['User-Agent'] = 'tabut-app';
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
          acceptsRanges = (res.headers['accept-ranges'] ?? '').contains(
            'bytes',
          );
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
    req.headers['User-Agent'] = 'tabut-app';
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
      // v1.8.3: stall watchdog — a stream with no chunk for
      // 30 s throws here instead of hanging forever (see
      // _streamStallTimeout); the caller falls back / fails
      // with a visible error.
      await for (final chunk in res.stream.timeout(_streamStallTimeout)) {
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
    req.headers['User-Agent'] = 'tabut-app';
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
      // v1.8.3: stall watchdog, same as the segment download.
      await for (final chunk in res.stream.timeout(_streamStallTimeout)) {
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
  /// own FileProvider (AndroidManifest + res/xml/filepaths_app.xml)
  /// shares the APK with the installer.
  static const _installChannel = MethodChannel('burak/install');

  Future<bool> installApk(String path) async {
    // v1.6.7: the screen stays awake for the install too — the
    // installer is a separate app, so the wakelock is released
    // 2 minutes after it opens (long enough to tap through it),
    // never held forever. If the installer never opened, the
    // wakelock is released at once.
    await _holdWakelock();
    bool ok = false;
    try {
      ok =
          await _installChannel.invokeMethod<bool>('installApk', {
            'path': path,
          }) ??
          false;
    } catch (_) {
      ok = false;
    }
    if (ok) {
      unawaited(Future.delayed(const Duration(minutes: 2), _releaseWakelock));
    } else {
      await _releaseWakelock();
    }
    return ok;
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
