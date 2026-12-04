import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../services/app_updater.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';

/// In-app update as a MODERN, SIMPLE centered dialog (v1.4.7
/// redesign — the old one had a red "Update available" pill and a
/// single Download button, and looked bad):
///
/// * App logo tile on top, "Update available" title, one version
///   line ("v1.4.6 → v1.4.7 · 12.4 MB"), release notes when there
///   are any. No pill, no red anywhere.
/// * Two buttons, always: "Skip update" (dismisses — and, on the
///   auto-show from Home, records the version so it does not nag
///   again for it) and "Update" (downloads, then becomes
///   "Install", green).
/// * While downloading: a round progress ring (v1.6.17) with the
///   % in the middle, the downloaded/total MB and a live MB/s
///   speed readout (v1.6.13) underneath, and a Cancel button.
///   While installing: the same round ring (spinning) +
///   "Installing…".
///
/// v1.6.7 — BACKGROUND DOWNLOAD: the APK usually downloads
/// itself the moment the app opens (AppUpdater
/// startBackgroundDownload), silently, with the screen kept
/// awake. This dialog never starts a second download — it
/// MIRRORS the one background download (AppUpdater
/// downloadChanged): while it runs the dialog shows its LIVE
/// progress (ring + MB + MB/s); when it finishes the title
/// becomes "Download complete" and the green Install button
/// installs the already-downloaded file. "Hide" dismisses the
/// dialog mid-download WITHOUT cancelling it — it keeps running
/// and the completed dialog appears when it is done. Tapping
/// outside also hides it, for the same reason. The Update
/// button is the manual start when no download is running yet.
///
/// The dialog opens ONLY when an update is actually available —
/// never when up to date (the Settings card just shows "Latest
/// version" then) and never when the check failed.
///
/// States (kept honest, never a lie):
/// * an update exists → logo + versions + Skip / Update.
/// * up to date → green "You're up to date." — only when the
///   latest version was actually fetched and compared (see
///   [AppUpdater.lastKnownLatestVersion]); a failed check never
///   claims up-to-date, it says "Couldn't check for updates."
/// * NO release published yet (404) → "No update published yet"
///   in a neutral tone — NOT a red error. Until a release (tag +
///   APK) is published, there is simply nothing to download, and
///   no code can invent one.
/// * rate-limited / offline → the plain reason, in plain text.
///
/// Dismissing the dialog mid-download is safe: every setState is
/// guarded by [mounted], and the download lives in AppUpdater,
/// not in this dialog — hiding it never cancels anything. A
/// completed download is verified (byte count == expected size)
/// before Install is ever offered, so a stale/partial file can
/// never be installed.
Future<void> showUpdateDialog(
  BuildContext context, {
  UpdateInfo? knownUpdate,
  ValueChanged<String>? onSkip,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: _UpdateDialog(knownUpdate: knownUpdate, onSkip: onSkip),
    ),
  );
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({this.knownUpdate, this.onSkip});
  final UpdateInfo? knownUpdate;

  /// Called with the latest version when the user taps "Skip
  /// update" — the caller records it so the auto-show does not
  /// nag again for this version. Null = no recording (explicit
  /// open from Settings always shows).
  final ValueChanged<String>? onSkip;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  UpdateInfo? _latest;

  /// Latest version the last check actually SAW (v1.1.22) — the
  /// tag GitHub returned, even when it is not newer. Without this
  /// the Latest card showed "—" while the sheet still claimed
  /// "You are up to date."
  String? _latestKnown;

  /// Installed version, for the "v1.4.6 → v1.4.7" line.
  String? _installedVersion;
  bool _checking = false;
  bool _downloading = false;
  double _progress = 0;

  /// Bytes downloaded so far, total APK bytes (0 when unknown)
  /// and live download speed in bytes/sec (v1.6.13) — shown
  /// under the progress ring so the user can SEE the speed.
  int _receivedBytes = 0;
  int _totalBytes = 0;
  double _speedBytesPerSec = 0;
  String? _downloadedPath;
  bool _installing = false;
  String? _error;
  bool _noRelease = false;

  /// True only after a real check finished with no update and no
  /// error AND the latest version was actually fetched and
  /// compared — never on the first frame before the check runs,
  /// and never when the latest version is unknown.
  bool get _upToDate =>
      !_checking &&
      _latest == null &&
      _error == null &&
      !_noRelease &&
      _latestKnown != null;

  @override
  void initState() {
    super.initState();
    _latest = widget.knownUpdate;
    if (_latest != null) _latestKnown = _latest!.version;
    // v1.6.7: mirror the ONE background download — progress,
    // completion and failure all arrive here, live.
    AppUpdater.instance.downloadChanged.addListener(_onUpdaterChanged);
    _syncFromUpdater();
    _load();
  }

  @override
  void dispose() {
    AppUpdater.instance.downloadChanged.removeListener(_onUpdaterChanged);
    super.dispose();
  }

  void _onUpdaterChanged() {
    if (mounted) setState(_syncFromUpdater);
  }

  /// Copy the background-download state for THIS update into the
  /// dialog's fields (v1.6.7). The dialog never owns the download
  /// — it only shows what AppUpdater is doing, so a dismissed
  /// dialog, a navigation away, or reopening it always shows the
  /// true state. Does nothing when the background download is
  /// for a different version (or none).
  void _syncFromUpdater() {
    final info = _latest;
    if (info == null) return;
    final u = AppUpdater.instance;
    if (u.backgroundUpdate?.version != info.version) return;
    _downloading = u.isBackgroundDownloading;
    _progress = u.backgroundTotal > 0
        ? (u.backgroundReceived / u.backgroundTotal).clamp(0.0, 1.0)
        : (u.backgroundProgress);
    _receivedBytes = u.backgroundReceived;
    _totalBytes = u.backgroundTotal;
    _speedBytesPerSec = u.backgroundSpeed;
    _downloadedPath = u.backgroundDownloadedPath;
    // A failed background download shows its plain reason here,
    // with the Update button left as the retry.
    if (_downloadedPath == null && !_downloading) {
      _error = u.backgroundError;
    } else {
      _error = null;
    }
  }

  Future<void> _load() async {
    if (_latest == null) await _check();
    try {
      final v = await AppUpdater.instance.currentVersion();
      if (mounted) setState(() => _installedVersion = v);
    } catch (_) {
      // Installed version unknown — the version line just shows
      // the latest version alone.
    }
    // v1.6.7: a download that finished before this dialog opened
    // (e.g. in an earlier app run) is offered as Install at once
    // — verified by byte count inside completedPathFor, so a
    // stale/partial file never appears here.
    final info = _latest;
    if (info != null) {
      final path = await AppUpdater.instance.completedPathFor(info);
      if (mounted && path != null) {
        setState(() {
          _downloadedPath = path;
          _downloading = false;
        });
      }
    }
    // v1.6.10: an update known here but not yet downloaded starts
    // downloading at once — see [_maybeStartBackgroundDownload].
    if (mounted) _maybeStartBackgroundDownload();
  }

  /// Start the ONE background download for the update this
  /// dialog shows (v1.6.10): ANY check that finds an update
  /// starts the download at once — the dialog must never sit on
  /// a dead Update button while an update is known to exist (the
  /// exact bug the user reported: Settings found v1.6.8, the
  /// dialog showed Skip / Update, and nothing downloaded until
  /// he tapped it). The download is joined, never duplicated,
  /// when one is already running/finished for this version (see
  /// [AppUpdater.startBackgroundDownload]); progress and
  /// completion arrive live via the downloadChanged listener.
  /// Explicitly opening this dialog is the user looking at the
  /// update, so it starts even for a version skipped on entry —
  /// Skip only suppresses the automatic Home pop-up, never a
  /// download the user chose to look at. Install in Settings is
  /// never hidden by a Skip, for the same reason.
  void _maybeStartBackgroundDownload() {
    final info = _latest;
    if (info == null) return;
    if (_downloadedPath != null) return;
    final u = AppUpdater.instance;
    if (u.backgroundUpdate?.version == info.version &&
        (u.isBackgroundDownloading || u.backgroundDownloadedPath != null)) {
      return;
    }
    unawaited(u.startBackgroundDownload(info));
    if (mounted) setState(_syncFromUpdater);
  }

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _error = null;
      _noRelease = false;
    });
    final latest = await AppUpdater.instance.checkForUpdate();
    if (!mounted) return;
    setState(() {
      _checking = false;
      _latest = latest;
      _latestKnown = AppUpdater.instance.lastKnownLatestVersion;
      _noRelease = AppUpdater.instance.lastCheckNoRelease;
      // A failed check must say so — showing "You are up to date"
      // when GitHub was never reached hid real updates. The
      // no-release state has no error at all (see _noRelease).
      _error = latest == null && !_noRelease
          ? AppUpdater.instance.lastCheckError
          : null;
    });
    // v1.6.7: this fresh check may have found the version the
    // background download is already fetching (or finished) —
    // mirror it instead of showing a dead Update button.
    // v1.6.10: and if nothing is downloading yet, start it now
    // — a manual check that finds an update downloads it at
    // once, exactly like the automatic one.
    if (mounted) setState(_syncFromUpdater);
    if (mounted) _maybeStartBackgroundDownload();
  }

  /// Start (or join) the ONE background download (v1.6.7). The
  /// manual Update button is the same download the app starts
  /// by itself on launch — if it is already running, this is a
  /// no-op and the live progress below is what the user sees.
  /// Completion / failure arrives via the downloadChanged
  /// listener, never by awaiting here — hiding the dialog
  /// mid-download is safe and never cancels it.
  Future<void> _download() async {
    final info = _latest;
    if (info == null) return;
    if (_downloadedPath != null) return;
    if (AppUpdater.instance.isBackgroundDownloading) return;
    setState(() {
      _downloading = true;
      _progress = 0;
      _receivedBytes = 0;
      _totalBytes = 0;
      _speedBytesPerSec = 0;
      _error = null;
    });
    await AppUpdater.instance.startBackgroundDownload(info);
    if (mounted) setState(_syncFromUpdater);
  }

  Future<void> _install() async {
    final path = _downloadedPath;
    if (path == null) return;
    setState(() => _installing = true);
    final ok = await AppUpdater.instance.installApk(path);
    if (!mounted) return;
    setState(() => _installing = false);
    if (!ok) {
      showInfoSnack(context, 'Could not open the installer. Try again.');
    }
  }

  /// "Skip update": record the version (auto-show only) and close.
  void _skip() {
    final latest = _latest;
    if (latest != null) widget.onSkip?.call(latest.version);
    Navigator.pop(context);
  }

  String _sizeLabel(int bytes) {
    if (bytes <= 0) return '';
    return ' · ${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _mbLabel(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  String _speedLabel() {
    final s = _speedBytesPerSec;
    if (s < 1024) return '${s.toStringAsFixed(0)} B/s';
    if (s < 1024 * 1024) return '${(s / 1024).toStringAsFixed(0)} KB/s';
    return '${(s / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final latest = _latest;
    final upToDate = _upToDate;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_checking && latest == null) ...[
              const SizedBox(height: 8),
              Center(child: _progressRing(size: 96, strokeWidth: 7)),
              const SizedBox(height: 16),
              const Text(
                'Checking for updates…',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 20),
              _closeButton(),
            ] else if (latest != null) ...[
              // Bare logo (v1.6.16): no tile, no background —
              // just the mark. White variant in dark theme,
              // black mark in light theme.
              Center(
                child: SvgPicture.asset(
                  Theme.of(context).brightness == Brightness.dark
                      ? 'assets/app_logo_white.svg'
                      : 'assets/app_logo.svg',
                  width: 56,
                  height: 56,
                ),
              ),
              const SizedBox(height: 16),
              // Title — plain text, no pill, no red. v1.6.7: once
              // the background download has finished, this is a
              // completed download waiting for Install, not a
              // fresh "update available".
              Text(
                _downloadedPath != null
                    ? 'Download complete'
                    : 'Update available',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              // Version line: installed → latest (+ size).
              Text(
                _installedVersion == null
                    ? 'v${latest.version}${_sizeLabel(latest.sizeBytes)}'
                    : 'v$_installedVersion → v${latest.version}${_sizeLabel(latest.sizeBytes)}',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
              ),
              // Release notes when there are any.
              if (latest.notes.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  latest.notes,
                  textAlign: TextAlign.center,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              // Action area by download state.
              if (_downloading) ...[
                // Round progress ring (v1.6.17): the loading is a
                // circle, not a straight line — app blue on a
                // subtle track, round caps, the % in the middle.
                Center(child: _progressRing(value: _progress, size: 112)),
                const SizedBox(height: 12),
                // Live speed readout (v1.6.13): downloaded / total
                // + MB/s, so the user can see the download is fast.
                // v1.8.3: before the first byte, say what is
                // happening — "0.0 MB · 0 B/s" looked dead while
                // the app was still connecting to GitHub.
                Text(
                  _receivedBytes == 0
                      ? 'Connecting to GitHub…'
                      : _totalBytes > 0
                      ? '${_mbLabel(_receivedBytes)} / ${_mbLabel(_totalBytes)} · ${_speedLabel()}'
                      : '${_mbLabel(_receivedBytes)} · ${_speedLabel()}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                _hideButton(),
              ] else if (_downloadedPath != null) ...[
                if (_installing) ...[
                  Center(child: _progressRing(size: 96, strokeWidth: 7)),
                  const SizedBox(height: 12),
                  Text(
                    'Installing…',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ] else
                  // v1.7.0: both actions are the shared pill
                  // component — Skip neutral, Install green
                  // (success). _twoButtons already gives each an
                  // equal Expanded slot.
                  _twoButtons(
                    left: BuraqPillButton(
                      label: 'Skip update',
                      onPressed: _skip,
                      variant: BuraqPillVariant.neutral,
                    ),
                    right: BuraqPillButton(
                      icon: Icons.install_mobile_rounded,
                      label: 'Install',
                      onPressed: _install,
                      variant: BuraqPillVariant.success,
                    ),
                  ),
              ] else ...[
                _twoButtons(
                  left: BuraqPillButton(
                    label: 'Skip update',
                    onPressed: _skip,
                    variant: BuraqPillVariant.neutral,
                  ),
                  right: BuraqPillButton(
                    label: 'Update',
                    onPressed: _download,
                    variant: BuraqPillVariant.primary,
                  ),
                ),
              ],
              // Download errors: the plain reason, one short line.
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ] else if (upToDate) ...[
              const Center(
                child: Icon(
                  Icons.check_circle_rounded,
                  size: 48,
                  color: Colors.green,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                "You're up to date.",
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
              if (_latestKnown != null) ...[
                const SizedBox(height: 4),
                Text(
                  'v$_latestKnown',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              _closeButton(),
            ] else ...[
              const SizedBox(height: 8),
              const Center(
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 40,
                  color: Colors.grey,
                ),
              ),
              const SizedBox(height: 14),
              Text(
                _noRelease
                    ? 'No update published yet.'
                    : (_error ?? "Couldn't check for updates."),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 20),
              _closeButton(),
            ],
          ],
        ),
      ),
    );
  }

  /// Two equal buttons in a row: Skip on the left, the action on
  /// the right.
  Widget _twoButtons({required Widget left, required Widget right}) {
    return Row(
      children: [
        Expanded(child: left),
        const SizedBox(width: 8),
        Expanded(child: right),
      ],
    );
  }

  Widget _closeButton() {
    return SizedBox(
      width: double.infinity,
      child: TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Close'),
      ),
    );
  }

  /// Round progress ring (v1.6.17): the update loading is a
  /// circle, not a straight line — app blue (#0073E7) on a subtle
  /// track, round stroke caps, modern and consistent across the
  /// checking / downloading / installing states. Determinate
  /// when [value] is given (the % sits in the middle);
  /// indeterminate (spinning) when null.
  Widget _progressRing({
    double? value,
    double size = 96,
    double strokeWidth = 8,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          SizedBox(
            width: size,
            height: size,
            child: CircularProgressIndicator(
              value: value,
              strokeWidth: strokeWidth,
              strokeCap: StrokeCap.round,
              backgroundColor: scheme.surfaceContainerHighest,
              valueColor: const AlwaysStoppedAnimation<Color>(
                AppColors.ownBubble,
              ),
            ),
          ),
          if (value != null)
            Text(
              '${(value * 100).round()}%',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
        ],
      ),
    );
  }

  /// "Hide" (v1.6.7, was "Cancel"): dismisses the dialog
  /// mid-download WITHOUT cancelling it — the download lives in
  /// AppUpdater and keeps running in the background; the
  /// completed dialog appears when it finishes.
  Widget _hideButton() {
    return SizedBox(
      width: double.infinity,
      child: TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Hide'),
      ),
    );
  }
}
