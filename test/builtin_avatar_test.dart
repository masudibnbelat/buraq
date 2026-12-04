// Built-in avatar assets (v1.9.3): every illustration must
// decode and rasterize through the same flutter_svg path the
// app uses at runtime, and the deterministic assignment must
// be stable for the same key.
import 'package:buraq/services/builtin_avatar.dart';
import 'package:flutter_test/flutter_test.dart';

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
