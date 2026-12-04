// Location: lib/screens/linked_devices_sheet.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/linked_devices.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'link_device_scan_screen.dart';

/// "Link a device" (v1.7.4): the modal opened from the
/// Devices card in Settings. Title "Linked devices", a
/// primary "Add new device" button on top, the device list
/// below it.
///
/// The list is the LOCAL record (see linked_devices.dart):
/// this phone first — real, from device_info_plus, with a
/// "This device" badge and "Active now" — then every device
/// whose link code was scanned on this phone, with its link
/// date and an Unlink action that removes only this phone's
/// local record. The current device has NO unlink action
/// here — signing out is the Log out row in Settings. Empty
/// state when no other device is linked yet.
///
/// The sheet refreshes after a scan (the scanner pops with
/// `true`) and after an unlink.
Future<void> showLinkedDevicesSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => const _LinkedDevicesSheet(),
  );
}

class _LinkedDevicesSheet extends StatefulWidget {
  const _LinkedDevicesSheet();

  @override
  State<_LinkedDevicesSheet> createState() => _LinkedDevicesSheetState();
}

class _LinkedDevicesSheetState extends State<_LinkedDevicesSheet> {
  String _thisDevice = 'This device';
  List<LinkedDevice> _linked = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final label = await currentDeviceLabel();
    final linked = await LinkedDevicesStore.load();
    if (!mounted) return;
    setState(() {
      _thisDevice = label;
      _linked = linked;
      _loading = false;
    });
  }

  Future<void> _addNewDevice() async {
    final added = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => const LinkDeviceScanScreen()),
    );
    // The scanner pops with true only when a code was
    // recorded; on back / invalid codes it pops with null
    // and there is nothing to refresh.
    if (added == true) _reload();
  }

  Future<void> _unlink(LinkedDevice device) async {
    final confirmed = await showGeneralDialog<bool>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Cancel',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (ctx, _, _) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Unlink this device?'),
        content: Text(
          'Tabut will forget ${device.name} on this phone. '
          'It does not log that device out — linked devices '
          'are only listed here, they are not synced.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          // v1.7.0: shared pill — danger ("Unlink").
          BuraqPillButton(
            label: 'Unlink',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
          ),
        ],
      ),
      transitionBuilder: (ctx, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutBack,
        );
        return ScaleTransition(
          scale: Tween<double>(begin: 0.85, end: 1.0).animate(curved),
          child: FadeTransition(opacity: animation, child: child),
        );
      },
    );
    if (confirmed != true) return;
    await LinkedDevicesStore.remove(device.id);
    if (!mounted) return;
    showInfoSnack(context, '${device.name} unlinked.');
    _reload();
  }

  /// "4 Dec 2026" — the linked date under a device row.
  String _linkedDateLabel(int linkedAtMs) {
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final date = DateTime.fromMillisecondsSinceEpoch(linkedAtMs);
    return '${date.day} ${months[date.month - 1]} ${date.year}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final titleSize = math.min(Responsive.wPct(context, 0.055), 20.0);
    final nameSize = math.min(Responsive.wPct(context, 0.045), 17.0);
    final subSize = math.min(Responsive.wPct(context, 0.036), 14.0);
    final iconSize = Responsive.wPct(
      context,
      0.13,
    ).clamp(48.0, 56.0).toDouble();
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          // Same shell metrics as the Settings edit sheets:
          // fixed 20/12/20/24 padding and a 40x4 drag handle.
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: SlideFadeIn(
            delay: const Duration(milliseconds: 40),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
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
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Linked devices',
                        style: TextStyle(
                          fontSize: titleSize,
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(
                        Icons.close_rounded,
                        size: math.min(Responsive.wPct(context, 0.06), 24.0),
                        color: scheme.onSurfaceVariant,
                      ),
                      tooltip: 'Close',
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                BuraqPillButton(
                  icon: Icons.qr_code_scanner_rounded,
                  label: 'Add new device',
                  onPressed: _addNewDevice,
                  variant: BuraqPillVariant.primary,
                  fullWidth: true,
                ),
                SizedBox(height: Responsive.hPct(context, 0.015)),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else
                  Flexible(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.of(context).size.height * 0.5,
                      ),
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          _deviceRow(
                            icon: Icons.smartphone_rounded,
                            name: _thisDevice,
                            subtitle: 'Active now',
                            badge: 'This device',
                            scheme: scheme,
                            iconSize: iconSize,
                            nameSize: nameSize,
                            subSize: subSize,
                          ),
                          if (_linked.isEmpty)
                            Padding(
                              padding: EdgeInsets.symmetric(
                                vertical: Responsive.hPct(context, 0.02),
                              ),
                              child: Text(
                                'No other devices linked yet.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: subSize,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            )
                          else
                            for (final device in _linked)
                              _deviceRow(
                                icon: Icons.devices_rounded,
                                name: device.name,
                                subtitle:
                                    'Linked ${_linkedDateLabel(device.linkedAtMs)}',
                                scheme: scheme,
                                iconSize: iconSize,
                                nameSize: nameSize,
                                subSize: subSize,
                                onUnlink: () => _unlink(device),
                              ),
                        ],
                      ),
                    ),
                  ),
                SizedBox(height: Responsive.hPct(context, 0.015)),
                // Honest note: this list is local only — the
                // server has no device registry, so only
                // devices linked from this phone can appear
                // here (see linked_devices.dart).
                Text(
                  'Only devices linked from this phone are listed.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: math.min(Responsive.wPct(context, 0.033), 12.0),
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// One device row: icon tile + name + subtitle, and either
  /// the "This device" badge (current phone) or an Unlink
  /// action (a linked device).
  Widget _deviceRow({
    required IconData icon,
    required String name,
    required String subtitle,
    String? badge,
    VoidCallback? onUnlink,
    required ColorScheme scheme,
    required double iconSize,
    required double nameSize,
    required double subSize,
  }) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: Responsive.hPct(context, 0.012)),
      child: Row(
        children: [
          Container(
            width: iconSize,
            height: iconSize,
            decoration: BoxDecoration(
              color: scheme.primaryContainer,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(
              icon,
              size: iconSize * 0.52,
              color: scheme.onPrimaryContainer,
            ),
          ),
          SizedBox(width: Responsive.wPct(context, 0.035)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  name,
                  style: TextStyle(
                    fontSize: nameSize,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: subSize,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (badge != null) ...[
            SizedBox(width: Responsive.wPct(context, 0.02)),
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: math.min(Responsive.wPct(context, 0.025), 10.0),
                vertical: Responsive.hPct(context, 0.006),
              ),
              decoration: BoxDecoration(
                color: scheme.primary,
                borderRadius: BorderRadius.circular(
                  math.min(Responsive.wPct(context, 0.04), 14.0),
                ),
              ),
              child: Text(
                badge,
                style: TextStyle(
                  fontSize: math.min(Responsive.wPct(context, 0.032), 12.0),
                  fontWeight: FontWeight.w700,
                  color: scheme.onPrimary,
                ),
              ),
            ),
          ],
          if (onUnlink != null) ...[
            SizedBox(width: Responsive.wPct(context, 0.02)),
            TextButton(
              onPressed: onUnlink,
              child: Text(
                'Unlink',
                style: TextStyle(
                  fontSize: subSize,
                  fontWeight: FontWeight.w600,
                  color: scheme.error,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
