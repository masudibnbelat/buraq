// Location: lib/services/linked_devices.dart
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Linked devices (v1.7.4) — the LOCAL record of devices linked
/// to this account, kept in SharedPreferences.
///
/// HONEST LIMIT — read this before extending: the server
/// (0.6.15) has NO database and NO device registry, so it
/// cannot tell this phone which other devices are actually
/// logged in, and scanning a QR cannot log another phone in
/// by itself. The list in the "Link a device" modal is
/// therefore only: this device (real, from device_info_plus)
/// + devices whose link code was scanned on THIS phone.
/// Nothing here is a server fact, and no device is ever
/// invented. True cross-device linking — a second phone
/// logging in via QR and messages reaching both — needs a
/// server-side device-linking flow (a 0.6.16 job), not this
/// store.
///
/// Link-code format accepted by the scanner (see
/// [parseDeviceLinkCode]):
/// * `tabut://link-device/<code>` (current)
/// * `buraq://link-device/<code>` (compatibility — old name)
/// * optional `?name=<device name>` query, URL-decoded; when
///   absent the device is shown as "Unknown device".
/// The <code> itself is an opaque token (alphanumerics, dash,
/// underscore, at least 4 chars); it is the record's id.
class LinkedDevice {
  const LinkedDevice({
    required this.id,
    required this.name,
    required this.linkedAtMs,
  });

  factory LinkedDevice.fromJson(Map<String, dynamic> json) => LinkedDevice(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? 'Unknown device',
    linkedAtMs: json['linkedAtMs'] as int? ?? 0,
  );

  /// The link code that was scanned — the record's id.
  final String id;

  /// Device name from the code's `?name=` query, else
  /// "Unknown device".
  final String name;

  /// When the code was scanned on this phone (epoch ms).
  final int linkedAtMs;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'linkedAtMs': linkedAtMs,
  };
}

/// The scanned link code, parsed: the opaque token + the
/// optional device name from `?name=`. Null = not a device
/// link code at all (user QR, invite link, random QR, …).
class DeviceLinkCode {
  const DeviceLinkCode({required this.code, this.name});
  final String code;
  final String? name;
}

DeviceLinkCode? parseDeviceLinkCode(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final uri = Uri.tryParse(text);
  if (uri == null) return null;
  if (uri.scheme != 'tabut' && uri.scheme != 'buraq') return null;
  if (uri.host != 'link-device') return null;
  // Path is "/<code>" — exactly one segment.
  if (uri.pathSegments.length != 1) return null;
  final code = uri.pathSegments.first;
  if (!RegExp(r'^[A-Za-z0-9_-]{4,64}$').hasMatch(code)) return null;
  final name = uri.queryParameters['name']?.trim();
  return DeviceLinkCode(
    code: code,
    name: name == null || name.isEmpty ? null : name,
  );
}

/// The small local record: this phone never asks the server
/// for a device list — it just reads/writes its own prefs.
class LinkedDevicesStore {
  static const String _key = 'linked_devices_v1';

  /// Devices linked by scanning a code on this phone, oldest
  /// first. Never includes this device — the sheet adds that
  /// row itself from [currentDeviceLabel].
  static Future<List<LinkedDevice>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_key) ?? const [];
    final devices = <LinkedDevice>[];
    for (final entry in raw) {
      try {
        final json = jsonDecode(entry);
        if (json is Map<String, dynamic>) {
          final device = LinkedDevice.fromJson(json);
          if (device.id.isNotEmpty) devices.add(device);
        }
      } catch (_) {
        // One corrupt entry must not wipe the rest.
        continue;
      }
    }
    return devices;
  }

  /// Record a scanned link code. Returns false (and stores
  /// nothing) when the same code was already linked.
  static Future<bool> add(DeviceLinkCode link) async {
    final devices = await load();
    if (devices.any((d) => d.id == link.code)) return false;
    devices.add(
      LinkedDevice(
        id: link.code,
        name: link.name ?? 'Unknown device',
        linkedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await _save(devices);
    return true;
  }

  /// Remove only this phone's local record of a device. This
  /// unlinks nothing on the other device and logs nothing out
  /// — there is no server side to tell (see the note at the
  /// top of this file).
  static Future<void> remove(String id) async {
    final devices = await load();
    devices.removeWhere((d) => d.id == id);
    await _save(devices);
  }

  static Future<void> _save(List<LinkedDevice> devices) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _key,
      devices.map((d) => jsonEncode(d.toJson())).toList(),
    );
  }
}

/// This phone, as the device list shows it — brand + model
/// from device_info_plus, e.g. "realme RMX2170". Never
/// guessed: on a platform without device info it falls back
/// to the plain "This device" label.
Future<String> currentDeviceLabel() async {
  try {
    if (Platform.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      final brand = info.brand.trim();
      final model = info.model.trim();
      if (brand.isEmpty && model.isEmpty) return 'This device';
      if (brand.isEmpty) return model;
      if (model.isEmpty) return brand;
      return '$brand $model';
    }
    if (Platform.isIOS) {
      final info = await DeviceInfoPlugin().iosInfo;
      final model = info.model.trim();
      return model.isEmpty ? 'This device' : 'Apple $model';
    }
  } catch (_) {
    // device_info_plus failing must not break Settings.
  }
  return 'This device';
}
