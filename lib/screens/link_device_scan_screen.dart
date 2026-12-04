// Location: lib/screens/link_device_scan_screen.dart
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../services/linked_devices.dart';
import '../widgets/common.dart';

/// Scan a device-link code (v1.7.4): the scanner opened from
/// "Add new device" in the Linked devices sheet.
///
/// This is NOT the user-QR scanner ([QrScanScreen] resolves
/// `buraq://user/<username>` codes to profiles — the wrong
/// flow here). This screen accepts ONLY a device-link code:
/// `tabut://link-device/<code>` (or `buraq://link-device/…`
/// for compatibility) — see [parseDeviceLinkCode]. Any other
/// code (user QR, invite link, random QR) shows a plain
/// message and keeps scanning.
///
/// A valid code is recorded locally ([LinkedDevicesStore])
/// and the screen pops with `true` so the sheet refreshes
/// its list. Scanning the same code twice records nothing
/// and says so instead of adding a duplicate row.
class LinkDeviceScanScreen extends StatefulWidget {
  const LinkDeviceScanScreen({super.key});

  @override
  State<LinkDeviceScanScreen> createState() => _LinkDeviceScanScreenState();
}

class _LinkDeviceScanScreenState extends State<LinkDeviceScanScreen> {
  bool _handled = false;
  bool _saving = false;

  /// Last time an invalid-code message was shown — the
  /// scanner fires onDetect repeatedly for one code held in
  /// front of the camera, so without this the snackbar would
  /// spam every frame.
  DateTime? _lastInvalidAt;

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handled || _saving) return;
    final raw = capture.barcodes.firstOrNull?.rawValue;
    if (raw == null || raw.isEmpty) return;
    final link = parseDeviceLinkCode(raw);
    if (link == null) {
      final now = DateTime.now();
      if (_lastInvalidAt != null &&
          now.difference(_lastInvalidAt!).inMilliseconds < 2000) {
        return;
      }
      _lastInvalidAt = now;
      if (!mounted) return;
      showInfoSnack(context, 'This is not a device link code. Try again.');
      return;
    }
    _handled = true;
    setState(() => _saving = true);
    final added = await LinkedDevicesStore.add(link);
    if (!mounted) return;
    if (!added) {
      // Same code scanned twice: no duplicate row, keep
      // scanning so another device's code can be read.
      showInfoSnack(context, 'This device is already linked.');
      setState(() {
        _handled = false;
        _saving = false;
      });
      return;
    }
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan device code')),
      body: Stack(
        children: [
          MobileScanner(onDetect: _onDetect),
          Align(
            alignment: Alignment.center,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white, width: 2),
                borderRadius: BorderRadius.circular(16),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 32,
            child: Center(
              child: Text(
                _saving
                    ? 'Linking device…'
                    : 'Point the camera at a device link code',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  shadows: [Shadow(blurRadius: 6, color: Colors.black)],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
