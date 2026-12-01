import 'package:flutter/material.dart';

import '../services/app_updater.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// In-app update as a SMALL MODAL, not a full page: the About
/// card in Settings and the "Update available" dialog on Home
/// both open this sheet, and the check + download happen right
/// inside it.
///
/// Design (v1.1.23): even smaller and cleaner — ONLY the version
/// check. One status pill (Latest version / Update available /
/// Checking… / Couldn't check), one compact Installed-vs-Latest
/// comparison row, and the action. No icon, no title, no
/// descriptions, no extra text. While downloading, the action
/// becomes a ROUND progress ring with the % inside it; while
/// installing, an indeterminate ring. The sheet is small and
/// content-sized.
///
/// States (kept honest, never a lie):
/// * an update exists → version cards + Download / Install.
/// * up to date → green "You are up to date." — only when the
///   latest version was actually fetched and compared (see
///   [AppUpdater.lastKnownLatestVersion]); a failed check never
///   claims up-to-date, it says "Couldn't check for updates."
/// * NO release published on GitHub yet (404) → "No update
///   published yet" in a neutral tone — NOT a red error. Until a
///   release (tag + APK) is published in the public repo, there is
///   simply nothing to download, and no code can invent one.
/// * rate-limited / offline → the plain reason, in the error colour.
///
/// Dismissing the sheet mid-download is safe: every setState is
/// guarded by [mounted], and the download future simply finishes
/// unseen.
Future<void> showUpdateSheet(BuildContext context, {UpdateInfo? knownUpdate}) {
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (_) => _UpdateSheet(knownUpdate: knownUpdate),
  );
}

/// The update arrow the user picked (svgrepo "update-arrow",
/// viewBox 0 0 28 28), drawn as a Flutter [Path]. The SVG commands
/// were converted by hand — every `c`/`s` smooth-cubic reflection
/// resolved to absolute control points, verified against the
/// original path data:
///
/// M22,16 → c(22,20.41)(18.414,24)(14,24) → s(9.586,24)(6,20.41)(6,16)
/// → s(6,11.59)(9.586,8)(14,8) → arrowhead polygon up to (14,4)
/// → C(7.375,4)(2,9.371)(2,16) → s(2,22.629)(7.375,28)(14,28)
/// → s(20.625,28)(26,22.629)(26,16) → H22 → close.
///
/// The path is drawn scaled into whatever square [size] the painter
/// gets, filled with [color] (the theme blue at the call site).
/// Public (v1.1.22) so the Settings About card can reuse the same
/// artwork in its round icon.
class UpdateArrowPainter extends CustomPainter {
  const UpdateArrowPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 28;
    canvas.scale(scale, scale);
    final path = Path()
      ..moveTo(22, 16)
      ..cubicTo(22, 20.41, 18.414, 24, 14, 24)
      ..cubicTo(9.586, 24, 6, 20.41, 6, 16)
      ..cubicTo(6, 11.59, 9.586, 8, 14, 8)
      ..lineTo(16.359, 8.027)
      ..lineTo(15.195, 9.191)
      ..lineTo(18.023, 12.019)
      ..lineTo(24.035, 6)
      ..lineTo(18.023, 0)
      ..lineTo(15.195, 2.828)
      ..lineTo(16.375, 4)
      ..lineTo(14, 4)
      ..cubicTo(7.375, 4, 2, 9.371, 2, 16)
      ..cubicTo(2, 22.629, 7.375, 28, 14, 28)
      ..cubicTo(20.625, 28, 26, 22.629, 26, 16)
      ..lineTo(22, 16)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant UpdateArrowPainter old) => old.color != color;
}

class _UpdateSheet extends StatefulWidget {
  const _UpdateSheet({this.knownUpdate});
  final UpdateInfo? knownUpdate;

  @override
  State<_UpdateSheet> createState() => _UpdateSheetState();
}

class _UpdateSheetState extends State<_UpdateSheet> {
  String? _current;
  UpdateInfo? _latest;

  /// Latest version the last check actually SAW (v1.1.22) — the
  /// tag GitHub returned, even when it is not newer. Without this
  /// the Latest card showed "—" while the sheet still claimed
  /// "You are up to date."
  String? _latestKnown;
  bool _checking = false;
  bool _downloading = false;
  double _progress = 0;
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
      _current != null &&
      _latestKnown != null;

  @override
  void initState() {
    super.initState();
    _latest = widget.knownUpdate;
    if (_latest != null) _latestKnown = _latest!.version;
    _load();
  }

  Future<void> _load() async {
    final current = await AppUpdater.instance.currentVersion();
    if (!mounted) return;
    setState(() => _current = current);
    if (_latest == null) await _check();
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
      _error = null;
    });
    final path = await AppUpdater.instance.downloadApk(info, (p) {
      if (mounted) setState(() => _progress = p);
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

  String _sizeLabel(int bytes) {
    if (bytes <= 0) return '';
    return ' · ${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final latest = _latest;
    final upToDate = _upToDate;

    // Status pill: one short label for the current state — the only
    // text in the sheet besides the versions themselves. Green for
    // latest (same green as the Settings About card), red when an
    // update is available.
    final IconData pillIcon;
    final String pillLabel;
    final Color pillBg;
    final Color pillFg;
    if (_checking) {
      pillIcon = Icons.refresh_rounded;
      pillLabel = 'Checking…';
      pillBg = scheme.surfaceContainerHighest;
      pillFg = scheme.onSurfaceVariant;
    } else if (latest != null) {
      pillIcon = Icons.system_update_rounded;
      pillLabel = 'Update available';
      pillBg = scheme.errorContainer;
      pillFg = scheme.onErrorContainer;
    } else if (upToDate) {
      pillIcon = Icons.check_circle_rounded;
      pillLabel = 'Latest version';
      pillBg = Colors.green.withValues(alpha: 0.14);
      pillFg = Colors.green;
    } else if (_noRelease) {
      pillIcon = Icons.info_outline_rounded;
      pillLabel = 'No update published yet';
      pillBg = scheme.surfaceContainerHighest;
      pillFg = scheme.onSurfaceVariant;
    } else if (_error != null) {
      pillIcon = Icons.error_outline_rounded;
      pillLabel = "Couldn't check for updates";
      pillBg = scheme.errorContainer;
      pillFg = scheme.onErrorContainer;
    } else {
      pillIcon = Icons.info_outline_rounded;
      pillLabel = '';
      pillBg = scheme.surfaceContainerHighest;
      pillFg = scheme.onSurfaceVariant;
    }

    // Latest shows the version the check actually saw; "—" only
    // while it is genuinely unknown — and then the pill above never
    // claims up-to-date (see _upToDate).
    final latestVersion =
        latest?.version ?? _latestKnown ?? (_checking ? '…' : '—');

    return ResponsiveCenter(
      maxWidth: 600,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          Responsive.horizontalPadding(context),
          8,
          Responsive.horizontalPadding(context),
          20,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drag handle.
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            // Close button, top-right.
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded),
                visualDensity: VisualDensity.compact,
              ),
            ),
            // Status pill, centred.
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: pillBg,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_checking)
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: pillFg,
                        ),
                      )
                    else
                      Icon(pillIcon, size: 16, color: pillFg),
                    const SizedBox(width: 6),
                    Text(
                      pillLabel,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: pillFg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.018)),
            // Installed vs Latest — one compact comparison row.
            _VersionCompare(
              installed: _current ?? '…',
              latest: latestVersion,
              latestHighlight: latest != null,
              scheme: scheme,
            ),
            SizedBox(height: Responsive.hPct(context, 0.018)),
            // The only action. While downloading, the button
            // becomes a ROUND progress ring with the % inside it;
            // while installing, an indeterminate ring.
            if (latest != null && _downloadedPath == null) ...[
              if (_downloading)
                Center(
                  child: SizedBox(
                    width: 64,
                    height: 64,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox.expand(
                          child: CircularProgressIndicator(
                            value: _progress,
                            strokeWidth: 5,
                          ),
                        ),
                        Text(
                          '${(_progress * 100).round()}%',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              else
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _download,
                    icon: const Icon(Icons.download_rounded),
                    label: Text(
                      'Download ${latest.version}${_sizeLabel(latest.sizeBytes)}',
                    ),
                  ),
                ),
            ] else if (latest != null) ...[
              if (_installing)
                const Center(
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: CircularProgressIndicator(strokeWidth: 4),
                  ),
                )
              else
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _install,
                    icon: const Icon(Icons.install_mobile_rounded),
                    label: const Text('Install update'),
                  ),
                ),
            ],
            // Check errors: the plain reason, one short line.
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: scheme.error),
              ),
            ],
            const SizedBox(height: 4),
            Center(
              child: TextButton.icon(
                onPressed: (_checking || _downloading || _installing)
                    ? null
                    : _check,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Check again'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Installed vs Latest in ONE compact row: two version cells with
/// a small arrow between them. The Latest version tints in the
/// theme blue when an update is actually available.
class _VersionCompare extends StatelessWidget {
  const _VersionCompare({
    required this.installed,
    required this.latest,
    required this.scheme,
    this.latestHighlight = false,
  });

  final String installed;
  final String latest;
  final ColorScheme scheme;
  final bool latestHighlight;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Installed',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  installed,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          Icon(
            Icons.arrow_forward_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  'Latest',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  latest,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: latestHighlight ? scheme.primary : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
