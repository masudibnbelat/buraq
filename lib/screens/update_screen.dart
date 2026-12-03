import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../services/app_updater.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';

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
/// guarded by [mounted], and the download future simply finishes
/// unseen. Tapping outside does not dismiss it — Skip or Update
/// is the choice (the Android back button still closes it).
Future<void> showUpdateDialog(
  BuildContext context, {
  UpdateInfo? knownUpdate,
  ValueChanged<String>? onSkip,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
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
    _load();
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
  }

  Future<void> _download() async {
    final info = _latest;
    if (info == null) return;
    setState(() {
      _downloading = true;
      _progress = 0;
      _receivedBytes = 0;
      _totalBytes = 0;
      _speedBytesPerSec = 0;
      _error = null;
    });
    final path = await AppUpdater.instance.downloadApk(info, (
      received,
      total,
      speed,
    ) {
      if (mounted) {
        setState(() {
          _progress = total > 0 ? (received / total).clamp(0.0, 1.0) : 0;
          _receivedBytes = received;
          _totalBytes = total;
          _speedBytesPerSec = speed;
        });
      }
    });
    if (!mounted) return;
    setState(() => _downloading = false);
    if (path == null) {
      setState(
        () => _error = 'Download failed. Check your connection and try again.',
      );
    } else {
      setState(() => _downloadedPath = path);
    }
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
              // Title — plain text, no pill, no red.
              const Text(
                'Update available',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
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
                Text(
                  _totalBytes > 0
                      ? '${_mbLabel(_receivedBytes)} / ${_mbLabel(_totalBytes)} · ${_speedLabel()}'
                      : '${_mbLabel(_receivedBytes)} · ${_speedLabel()}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                _cancelButton(),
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
                  _twoButtons(
                    left: TextButton(
                      onPressed: _skip,
                      child: const Text('Skip update'),
                    ),
                    right: FilledButton.icon(
                      onPressed: _install,
                      icon: const Icon(Icons.install_mobile_rounded, size: 18),
                      label: const Text('Install'),
                      // Green Install button (v1.4.10): just "Install".
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.actionGreen,
                        foregroundColor: Colors.white,
                      ),
                    ),
                  ),
              ] else ...[
                _twoButtons(
                  left: TextButton(
                    onPressed: _skip,
                    child: const Text('Skip update'),
                  ),
                  right: FilledButton(
                    onPressed: _download,
                    child: const Text('Update'),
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
                AppColors.appBlue,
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

  Widget _cancelButton() {
    return SizedBox(
      width: double.infinity,
      child: TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
    );
  }
}
