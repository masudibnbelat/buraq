import 'package:flutter/material.dart';

import '../services/app_updater.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// In-app update as a SMALL MODAL, not a full page: the "Check for
/// updates" card in Settings and the "Update available" dialog on
/// Home both open this sheet, and the check + download happen
/// right inside it.
///
/// Design (v1.1.19): simple, modern, centred — a big update-arrow
/// hero (the user's own SVG artwork, drawn with [_UpdateArrowPainter]
/// so no extra package is needed), two clean version cards, one
/// status line, one primary action. The arrow is the spinner: it
/// rotates while checking, a check badge pops in when up to date,
/// and the update + Download button fade/slide in when a new
/// version is found.
///
/// States (kept honest, never a lie):
/// * an update exists → version cards + Download / Install.
/// * up to date → calm "You are up to date."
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
class _UpdateArrowPainter extends CustomPainter {
  const _UpdateArrowPainter(this.color);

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
  bool shouldRepaint(covariant _UpdateArrowPainter old) => old.color != color;
}

class _UpdateSheet extends StatefulWidget {
  const _UpdateSheet({this.knownUpdate});
  final UpdateInfo? knownUpdate;

  @override
  State<_UpdateSheet> createState() => _UpdateSheetState();
}

class _UpdateSheetState extends State<_UpdateSheet>
    with SingleTickerProviderStateMixin {
  String? _current;
  UpdateInfo? _latest;
  bool _checking = false;
  bool _downloading = false;
  double _progress = 0;
  String? _downloadedPath;
  String? _error;
  bool _noRelease = false;

  /// Spins the hero arrow while a check is running.
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  /// Pops the "up to date" check badge in (easeOutBack scale).
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 350),
  );
  late final Animation<double> _popScale = CurvedAnimation(
    parent: _pop,
    curve: Curves.easeOutBack,
  );

  /// Staggered entrance for the update-available block: notes first,
  /// then the Download button.
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 500),
  );
  late final Animation<double> _notesFade = CurvedAnimation(
    parent: _reveal,
    curve: const Interval(0.0, 0.6, curve: Curves.easeOut),
  );
  late final Animation<Offset> _notesSlide =
      Tween<Offset>(begin: const Offset(0, 0.12), end: Offset.zero).animate(
        CurvedAnimation(
          parent: _reveal,
          curve: const Interval(0.0, 0.6, curve: Curves.easeOut),
        ),
      );
  late final Animation<double> _buttonFade = CurvedAnimation(
    parent: _reveal,
    curve: const Interval(0.45, 1.0, curve: Curves.easeOut),
  );
  late final Animation<Offset> _buttonSlide =
      Tween<Offset>(begin: const Offset(0, 0.25), end: Offset.zero).animate(
        CurvedAnimation(
          parent: _reveal,
          curve: const Interval(0.45, 1.0, curve: Curves.easeOut),
        ),
      );

  /// True only after a real check finished with no update and no
  /// error — never on the first frame before the check runs.
  bool get _upToDate =>
      !_checking &&
      _latest == null &&
      _error == null &&
      !_noRelease &&
      _current != null;

  @override
  void initState() {
    super.initState();
    _latest = widget.knownUpdate;
    _load();
    if (_latest != null) {
      // Home already found an update: play its entrance once the
      // sheet is on screen.
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal.forward());
    }
  }

  @override
  void dispose() {
    _spin.dispose();
    _pop.dispose();
    _reveal.dispose();
    super.dispose();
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
    // The arrow starts spinning at once — that IS the checking
    // indicator, so "Check again" gets its rotation kick instantly.
    _spin.repeat();
    final latest = await AppUpdater.instance.checkForUpdate();
    if (!mounted) return;
    _spin.stop();
    _spin.reset();
    setState(() {
      _checking = false;
      _latest = latest;
      _noRelease = AppUpdater.instance.lastCheckNoRelease;
      // A failed check must say so — showing "You are up to date"
      // when GitHub was never reached hid real updates. The
      // no-release state has no error at all (see _noRelease).
      _error = latest == null && !_noRelease
          ? AppUpdater.instance.lastCheckError
          : null;
    });
    if (latest != null) {
      _reveal.forward(from: 0.0);
    } else if (_upToDate) {
      _pop.forward(from: 0.0);
    }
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
    final ok = await AppUpdater.instance.installApk(path);
    if (!ok && mounted) {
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
    final muted = TextStyle(color: scheme.onSurfaceVariant, fontSize: 13);
    final upToDate = _upToDate;

    // One short status line for the current state.
    final String status;
    if (_checking) {
      status = 'Checking for updates…';
    } else if (latest != null) {
      status = 'A new version is available.';
    } else if (upToDate) {
      status = 'You are up to date.';
    } else if (_noRelease) {
      status = 'No update published yet';
    } else if (_error != null) {
      status = "Couldn't check for updates.";
    } else {
      status = '';
    }

    return ResponsiveCenter(
      maxWidth: 600,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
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
            const SizedBox(height: 8),
            // Close button, top-right.
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded),
                visualDensity: VisualDensity.compact,
              ),
            ),
            // Hero: the user's update arrow in a soft tinted circle.
            // It rotates while checking; the check badge pops in
            // over its corner when the app is up to date.
            Center(
              child: SizedBox(
                width: 104,
                height: 104,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 88,
                      height: 88,
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: RotationTransition(
                        turns: _spin,
                        child: CustomPaint(
                          size: const Size(44, 44),
                          painter: _UpdateArrowPainter(scheme.primary),
                        ),
                      ),
                    ),
                    if (upToDate)
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: ScaleTransition(
                          scale: _popScale,
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: scheme.primary,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: scheme.surface,
                                width: 2,
                              ),
                            ),
                            child: const Icon(
                              Icons.check_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'App update',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              status,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                color: _error != null && latest == null
                    ? scheme.error
                    : scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            // Version cards: Installed / Latest, side by side.
            Row(
              children: [
                Expanded(
                  child: _VersionCard(
                    label: 'Installed',
                    version: _current ?? '…',
                    scheme: scheme,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _VersionCard(
                    label: 'Latest',
                    version: latest == null
                        ? (_checking ? '…' : '—')
                        : latest.version,
                    scheme: scheme,
                    highlight: latest != null,
                  ),
                ),
              ],
            ),
            // Update available: notes + action, staggered entrance.
            if (latest != null) ...[
              if (latest.notes.isNotEmpty) ...[
                const SizedBox(height: 20),
                FadeTransition(
                  opacity: _notesFade,
                  child: SlideTransition(
                    position: _notesSlide,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          "What's new",
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(latest.notes, style: muted),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 20),
              FadeTransition(
                opacity: _buttonFade,
                child: SlideTransition(
                  position: _buttonSlide,
                  child: _downloadedPath == null
                      ? (_downloading
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(4),
                                    child: LinearProgressIndicator(
                                      value: _progress,
                                      minHeight: 6,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    'Downloading… ${(_progress * 100).toStringAsFixed(0)}%',
                                    textAlign: TextAlign.center,
                                    style: muted,
                                  ),
                                ],
                              )
                            : SizedBox(
                                width: double.infinity,
                                child: FilledButton.icon(
                                  onPressed: _download,
                                  icon: const Icon(Icons.download_rounded),
                                  label: Text(
                                    'Download ${latest.version}${_sizeLabel(latest.sizeBytes)}',
                                  ),
                                ),
                              ))
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                onPressed: _install,
                                icon: const Icon(Icons.install_mobile_rounded),
                                label: const Text('Install update'),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              'Installs over the current app — chats and login stay as they are.',
                              textAlign: TextAlign.center,
                              style: muted,
                            ),
                          ],
                        ),
                ),
              ),
            ],
            // Up to date: one quiet line, nothing more.
            if (upToDate) ...[
              const SizedBox(height: 12),
              Text(
                'New releases from GitHub appear here automatically.',
                textAlign: TextAlign.center,
                style: muted,
              ),
            ],
            // No release yet: short neutral note.
            if (!_checking && latest == null && _noRelease) ...[
              const SizedBox(height: 12),
              Text(
                'Publish a release (tag + APK) on GitHub and check again.',
                textAlign: TextAlign.center,
                style: muted,
              ),
            ],
            // Check / download errors.
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: scheme.error),
              ),
            ],
            const SizedBox(height: 12),
            Center(
              child: TextButton.icon(
                onPressed: _checking ? null : _check,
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

/// One version card: small label on top, big version below.
/// The Latest card tints its version in the theme blue when an
/// update is actually available.
class _VersionCard extends StatelessWidget {
  const _VersionCard({
    required this.label,
    required this.version,
    required this.scheme,
    this.highlight = false,
  });

  final String label;
  final String version;
  final ColorScheme scheme;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Text(
            version,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: highlight ? scheme.primary : null,
            ),
          ),
        ],
      ),
    );
  }
}
