// Location: lib/services/builtin_avatar.dart
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_svg/flutter_svg.dart';

/// Built-in illustrated avatars (v1.9.3): twelve fresh flat
/// illustrations on soft pastel circles, in the style of the
/// grid the user sent — heart, house, watermelon, coconut drink,
/// party popper, balloon, book, briefcase, sunset, surfboard,
/// soccer ball, American football. Drawn for Tabut, not copied
/// from anywhere: no photo, no letter, a direct image.
///
/// A user or group with NO photo set shows one of these, chosen
/// DETERMINISTICALLY from their id (FNV-1a hash -> index), so
/// the same user/group always gets the same illustration on
/// every phone and every reload. A set photo still wins over
/// the illustration.
const List<String> kBuiltinAvatarAssets = [
  'assets/avatars/avatar_01.svg', // heart
  'assets/avatars/avatar_02.svg', // house
  'assets/avatars/avatar_03.svg', // watermelon slice
  'assets/avatars/avatar_04.svg', // coconut drink
  'assets/avatars/avatar_05.svg', // party popper
  'assets/avatars/avatar_06.svg', // balloon
  'assets/avatars/avatar_07.svg', // book
  'assets/avatars/avatar_08.svg', // briefcase
  'assets/avatars/avatar_09.svg', // sunset
  'assets/avatars/avatar_10.svg', // surfboard
  'assets/avatars/avatar_11.svg', // soccer ball
  'assets/avatars/avatar_12.svg', // American football
];

/// Deterministic index for [key] (username / group id): FNV-1a
/// 32-bit over the key's code units, mod 12. Stable across
/// phones, reloads and Dart versions — String.hashCode is
/// deliberately salted per run, so it must never be used here.
int builtinAvatarIndexFor(String key) {
  var hash = 0x811c9dc5;
  for (final unit in key.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return hash % kBuiltinAvatarAssets.length;
}

/// The illustration asset assigned to [key].
String builtinAvatarAssetFor(String key) =>
    kBuiltinAvatarAssets[builtinAvatarIndexFor(key)];

/// Rasterize one built-in avatar to PNG bytes (512 px square),
/// so a chosen illustration can be uploaded through the EXISTING
/// avatar / group-photo upload path (which takes image bytes and
/// converts to WebP/JPEG) — no server change: the illustration
/// becomes a real photo everyone sees. Returns null when the
/// SVG cannot be decoded.
///
/// The pastel circle fills the whole square: the picture is
/// scaled onto the canvas (cover + centred). dart:ui
/// Picture.toImage() does NOT scale — it draws the picture at
/// its NATURAL size, top-left aligned, into an image of the
/// requested size. The SVGs are 200x200 (viewBox only, no
/// width/height), so the old toImage(512, 512) left the
/// illustration in the top-left 200x200 of a mostly
/// transparent 512 canvas — after upload it showed small,
/// stuck in one corner of the round DP (v1.9.3 bug, group
/// "fucklore"; proven by test: opaque bbox was (0,0)-(199,199)
/// in a 512x512 PNG). The user photo flow (settings
/// _changeAvatar) uses this same function, so the same fix
/// covers it.
Future<Uint8List?> renderBuiltinAvatarPng(
  String asset, {
  int size = 512,
}) async {
  try {
    final info = await vg.loadPicture(SvgAssetLoader(asset), null);
    final picture = info.picture;
    final natural = info.size;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    if (natural.width > 0 &&
        natural.height > 0 &&
        natural.width.isFinite &&
        natural.height.isFinite) {
      final scale = math.max(size / natural.width, size / natural.height);
      final dx = (size - natural.width * scale) / 2;
      final dy = (size - natural.height * scale) / 2;
      canvas.translate(dx, dy);
      canvas.scale(scale);
    }
    canvas.drawPicture(picture);
    picture.dispose();
    final image = await recorder.endRecording().toImage(size, size);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return bytes?.buffer.asUint8List();
  } catch (_) {
    return null;
  }
}
