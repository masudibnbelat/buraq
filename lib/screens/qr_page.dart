import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import 'profile_screen.dart';
import 'qr_view_screen.dart';

/// Full-screen QR page (v1.1.22, Signal-style): a top pill toggle
/// switches between CODE (my QR) and SCAN (camera).
///
/// CODE: a big rounded card in the user's chosen colour holding
/// the white QR tile (app logo in the centre) of the invite link —
/// the same `${baseUrl}/invite/<username>` QrImageView that
/// invite_sheet.dart generates — username below with a copy icon,
/// then three round actions (Link / Share / Color) and the safety
/// note + Reset. Reset only resets the card colour: invite links
/// have no token or server state, so there is nothing to revoke
/// (only screen-share links are revocable — POST /share/revoke).
///
/// SCAN: live camera with a dimmed overlay + corner brackets, a
/// gallery button (analyse a QR photo), and the "Scan the QR Code
/// on your contact's device." hint. A successful scan follows the
/// documented scanned-QR path in qr_view_screen.dart:
/// [parseBuraqUserLink] → getProfile (404 = no such user, do not
/// open anything) → ProfileScreen(username:).
Future<void> showQrPage(BuildContext context) {
  return Navigator.push<void>(
    context,
    MaterialPageRoute(builder: (_) => const QrPage()),
  );
}

class QrPage extends StatefulWidget {
  const QrPage({super.key});

  @override
  State<QrPage> createState() => _QrPageState();
}

class _QrPageState extends State<QrPage> {
  static const _colorPrefKey = 'qr_card_color_idx';

  /// Card colours the Color button cycles through (blue first).
  static const _cardColors = <Color>[
    Color(0xFF2C6BED), // blue (default)
    Color(0xFF00897B), // teal
    Color(0xFF7C4DFF), // purple
    Color(0xFFE65100), // orange
  ];

  int _tab = 0; // 0 = Code, 1 = Scan
  int _colorIdx = 0;

  late final MobileScannerController _scanner = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
    autoStart: false,
  );

  /// True once a usable code is being handled — stops the camera
  /// from firing the same code again mid-navigation.
  bool _handled = false;

  /// Throttle for "not a Buraq code" notes so a bad code in frame
  /// does not spam a snackbar every frame.
  DateTime? _lastNoteAt;

  String get _me => AuthService.instance.username ?? '';

  String get _inviteLink => '${ApiConfig.baseUrl}/invite/$_me';

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      setState(() {
        _colorIdx = (prefs.getInt(_colorPrefKey) ?? 0).clamp(
          0,
          _cardColors.length - 1,
        );
      });
    });
  }

  @override
  void dispose() {
    _scanner.dispose();
    super.dispose();
  }

  Future<void> _saveColor() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_colorPrefKey, _colorIdx);
  }

  void _cycleColor() {
    setState(() => _colorIdx = (_colorIdx + 1) % _cardColors.length);
    unawaited(_saveColor());
  }

  void _resetColor() {
    setState(() => _colorIdx = 0);
    unawaited(_saveColor());
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Card colour reset')));
  }

  void _setTab(int tab) {
    if (_tab == tab) return;
    setState(() => _tab = tab);
    if (tab == 1) {
      _handled = false;
      unawaited(_scanner.start());
    } else {
      unawaited(_scanner.stop());
    }
  }

  Future<void> _copyInviteLink() async {
    await Clipboard.setData(ClipboardData(text: _inviteLink));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Invite link copied')));
  }

  void _shareInviteLink() {
    SharePlus.instance.share(
      ShareParams(text: 'Chat with me on Buraq: $_inviteLink'),
    );
  }

  void _showScanNote(String message) {
    if (!mounted) return;
    final now = DateTime.now();
    if (_lastNoteAt != null &&
        now.difference(_lastNoteAt!).inMilliseconds < 2500) {
      return;
    }
    _lastNoteAt = now;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled || _tab != 1) return;
    final raw = capture.barcodes.isNotEmpty
        ? capture.barcodes.first.rawValue
        : null;
    if (raw == null || raw.isEmpty) return;
    unawaited(_handleScanned(raw));
  }

  Future<void> _handleScanned(String raw) async {
    if (_handled) return;
    final username = parseBuraqUserLink(raw);
    if (username == null) {
      _showScanNote('This is not a Buraq QR code.');
      return;
    }
    if (username == _me.toLowerCase()) {
      _showScanNote("That's your own code.");
      return;
    }
    _handled = true;
    await _scanner.stop();
    try {
      await ApiClient().getProfile(username);
    } on ApiException catch (e) {
      if (!mounted) return;
      _handled = false;
      _showScanNote(
        e.isAccountGone ? 'No user with this username.' : e.message,
      );
      await _scanner.start();
      return;
    } catch (_) {
      if (!mounted) return;
      _handled = false;
      _showScanNote('Could not reach the server. Try again.');
      await _scanner.start();
      return;
    }
    if (!mounted) return;
    // Replace the QR page with the scanned person's profile.
    await Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => ProfileScreen(username: username)),
    );
  }

  Future<void> _pickFromGallery() async {
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null || !mounted || _tab != 1) return;
    await _scanner.stop();
    BarcodeCapture? capture;
    try {
      capture = await _scanner.analyzeImage(picked.path);
    } catch (_) {
      capture = null;
    }
    if (!mounted || _tab != 1) return;
    final raw = capture != null && capture.barcodes.isNotEmpty
        ? capture.barcodes.first.rawValue
        : null;
    if (raw == null || raw.isEmpty) {
      _showScanNote('No QR code found in this photo.');
      await _scanner.start();
      return;
    }
    await _handleScanned(raw);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // Deliberately dark like the reference screenshots, in both
      // app themes — a QR page, not a themed settings page.
      backgroundColor: const Color(0xFF121212),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                    tooltip: 'Close',
                  ),
                  Expanded(child: Center(child: _pillToggle())),
                  const SizedBox(width: 48),
                ],
              ),
            ),
            Expanded(child: _tab == 0 ? _codeTab() : _scanTab()),
          ],
        ),
      ),
    );
  }

  Widget _pillToggle() {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: Colors.white12,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _pill(label: 'Code', selected: _tab == 0, onTap: () => _setTab(0)),
          _pill(label: 'Scan', selected: _tab == 1, onTap: () => _setTab(1)),
        ],
      ),
    );
  }

  Widget _pill({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF2C6BED) : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.white : Colors.white70,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _codeTab() {
    final cardColor = _cardColors[_colorIdx];
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
      child: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(20, 28, 20, 24),
            decoration: BoxDecoration(
              color: cardColor,
              borderRadius: BorderRadius.circular(28),
            ),
            child: Column(
              children: [
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: QrImageView(
                    data: _inviteLink,
                    version: QrVersions.auto,
                    size: 210,
                    backgroundColor: Colors.white,
                    embeddedImage: const AssetImage('assets/app_logo.png'),
                    embeddedImageStyle: const QrEmbeddedImageStyle(
                      size: Size(48, 48),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                GestureDetector(
                  onTap: _copyInviteLink,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          '@$_me',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(
                        Icons.copy_rounded,
                        size: 18,
                        color: Colors.white,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _roundAction(
                icon: Icons.link_rounded,
                label: 'Link',
                onTap: _copyInviteLink,
              ),
              _roundAction(
                icon: Icons.share_rounded,
                label: 'Share',
                onTap: _shareInviteLink,
              ),
              _roundAction(
                icon: Icons.palette_rounded,
                label: 'Color',
                onTap: _cycleColor,
              ),
            ],
          ),
          const SizedBox(height: 24),
          const Text(
            'Only share your QR code and link with people you trust. '
            'Anyone with them can start a chat with you.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white70, fontSize: 13),
          ),
          const SizedBox(height: 8),
          TextButton(onPressed: _resetColor, child: const Text('Reset')),
        ],
      ),
    );
  }

  Widget _roundAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: Colors.white12,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Icon(icon, size: 24, color: Colors.white),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          style: const TextStyle(color: Colors.white70, fontSize: 12),
        ),
      ],
    );
  }

  Widget _scanTab() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final side = (constraints.maxWidth * 0.72).clamp(220.0, 300.0);
        final rect = Rect.fromCenter(
          center: Offset(
            constraints.maxWidth / 2,
            constraints.maxHeight / 2 - 32,
          ),
          width: side,
          height: side,
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            MobileScanner(
              controller: _scanner,
              onDetect: _onDetect,
              errorBuilder: (context, error) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.no_photography_rounded,
                        size: 48,
                        color: Colors.white54,
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Camera is not available.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Allow camera access in Settings to scan QR codes.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white70, fontSize: 13),
                      ),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () => _scanner.start(),
                        child: const Text('Try again'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            CustomPaint(
              size: Size.infinite,
              painter: _ScanOverlayPainter(rect),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 32,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    "Scan the QR Code on your contact's device.",
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white, fontSize: 15),
                  ),
                  const SizedBox(height: 20),
                  Material(
                    color: Colors.white12,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _pickFromGallery,
                      child: const Padding(
                        padding: EdgeInsets.all(14),
                        child: Icon(
                          Icons.photo_library_rounded,
                          size: 26,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Dims everything except the scan square, then draws white corner
/// brackets around it.
class _ScanOverlayPainter extends CustomPainter {
  const _ScanOverlayPainter(this.scanRect);
  final Rect scanRect;

  @override
  void paint(Canvas canvas, Size size) {
    final overlay = Path()..addRect(Offset.zero & size);
    final hole = Path()
      ..addRRect(RRect.fromRectAndRadius(scanRect, const Radius.circular(24)));
    final dim = Path.combine(PathOperation.difference, overlay, hole);
    canvas.drawPath(dim, Paint()..color = Colors.black.withValues(alpha: 0.55));

    final bracket = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;
    const arm = 28.0;
    final r = scanRect;
    canvas.drawPath(
      Path()
        ..moveTo(r.left, r.top + arm)
        ..lineTo(r.left, r.top)
        ..lineTo(r.left + arm, r.top),
      bracket,
    );
    canvas.drawPath(
      Path()
        ..moveTo(r.right - arm, r.top)
        ..lineTo(r.right, r.top)
        ..lineTo(r.right, r.top + arm),
      bracket,
    );
    canvas.drawPath(
      Path()
        ..moveTo(r.left, r.bottom - arm)
        ..lineTo(r.left, r.bottom)
        ..lineTo(r.left + arm, r.bottom),
      bracket,
    );
    canvas.drawPath(
      Path()
        ..moveTo(r.right - arm, r.bottom)
        ..lineTo(r.right, r.bottom)
        ..lineTo(r.right, r.bottom - arm),
      bracket,
    );
  }

  @override
  bool shouldRepaint(covariant _ScanOverlayPainter old) =>
      old.scanRect != scanRect;
}
