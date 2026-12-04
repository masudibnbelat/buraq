// Built-in avatar assets (v1.9.3): every illustration must
// decode and rasterize through the same flutter_svg path the
// app uses at runtime, and the deterministic assignment must
// be stable for the same key.
import 'package:buraq/services/builtin_avatar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  // Plain test(), NOT testWidgets: rasterizing needs the Flutter
  // binding (rootBundle + dart:ui), and testWidgets runs the body
  // in a fake-async zone where the vector-graphics decode of a
  // SECOND asset never completes (the first renders, the second
  // hangs forever — fake timers never fire, so even .timeout()
  // cannot rescue it). ensureInitialized gives rootBundle + the
  // engine in the REAL async zone, where all 12 render in turn.
  TestWidgetsFlutterBinding.ensureInitialized();
  test('all 12 built-in avatars decode and rasterize to PNG', () async {
    expect(kBuiltinAvatarAssets.length, 12);
    for (final asset in kBuiltinAvatarAssets) {
      final png = await renderBuiltinAvatarPng(asset);
      expect(png, isNotNull, reason: asset);
      expect(png!.length, greaterThan(1000), reason: asset);
      // PNG signature.
      expect(png.sublist(0, 8), [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
      ], reason: asset);
    }
  });

  test('rasterized avatar fills the whole square', () async {
    // Regression test for the v1.9.3 bug: Picture.toImage()
    // does not scale, so the old code drew the 200x200 SVG at
    // natural size in the top-left of the 512 canvas — the
    // uploaded photo showed small, stuck in one corner of the
    // round DP (group "fucklore"). The pastel circle touches
    // every edge of the square, so the mid-edge pixels must be
    // opaque, and the corners must stay transparent (the circle
    // does not reach them — the image is centred, not
    // stretched off-frame).
    for (final asset in kBuiltinAvatarAssets) {
      final png = await renderBuiltinAvatarPng(asset);
      expect(png, isNotNull, reason: asset);
      final decoded = img.decodePng(png!);
      expect(decoded, isNotNull, reason: asset);
      expect(decoded!.width, 512, reason: asset);
      expect(decoded.height, 512, reason: asset);
      for (final p in const [
        [256, 2],
        [256, 509],
        [2, 256],
        [509, 256],
        [256, 256],
      ]) {
        expect(
          decoded.getPixel(p[0], p[1]).a,
          greaterThan(0),
          reason: '$asset (${p[0]},${p[1]})',
        );
      }
      expect(decoded.getPixel(0, 0).a, 0, reason: asset);
    }
  });

  test('assignment is deterministic per key and spread across the set', () {
    expect(
      builtinAvatarAssetFor('professor'),
      builtinAvatarAssetFor('professor'),
    );
    expect(
      builtinAvatarAssetFor('group-abc123'),
      builtinAvatarAssetFor('group-abc123'),
    );
    // Distinct keys should not all collapse onto one illustration.
    final seen = <String>{
      for (final k in [
        'professor',
        'devil',
        'sagor',
        'asif',
        'angrbodanyx',
        'group-1',
        'group-2',
        'group-3',
        'user-x',
        'user-y',
      ])
        builtinAvatarAssetFor(k),
    };
    expect(seen.length, greaterThan(1));
  });
}
