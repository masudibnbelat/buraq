import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One accent preset. The plan (page 11) requires 8 presets + a custom
/// seed colour picker + per-chat accent support.
class AccentPreset {
  const AccentPreset(this.name, this.color);
  final String name;
  final Color color;
}

const List<AccentPreset> accentPresets = [
  AccentPreset('Blue', Color(0xFF2C6BED)),
  AccentPreset('Teal', Color(0xFF00897B)),
  AccentPreset('Green', Color(0xFF2E9E4F)),
  AccentPreset('Purple', Color(0xFF7C4DFF)),
  AccentPreset('Pink', Color(0xFFE91E63)),
  AccentPreset('Red', Color(0xFFD32F2F)),
  AccentPreset('Orange', Color(0xFFEF6C00)),
  AccentPreset('Mono', Color(0xFF616161)),
];

enum AppThemeMode { system, light, dark, amoled }

class ThemeSettings {
  const ThemeSettings({
    this.mode = AppThemeMode.system,
    // Signal blue — one colour for the whole app, no presets.
    this.seed = const Color(0xFF2C6BED),
    this.amoled = false,
  });
  final AppThemeMode mode;
  final Color seed;
  final bool amoled;

  ThemeSettings copyWith({AppThemeMode? mode, Color? seed, bool? amoled}) {
    return ThemeSettings(
      mode: mode ?? this.mode,
      seed: seed ?? this.seed,
      amoled: amoled ?? this.amoled,
    );
  }
}

/// Lightweight theme controller: a single ValueNotifier, no state
/// management package (plan page 11, rule 4).
///
/// FAST TOGGLE: the built ThemeData is cached and only rebuilt when
/// the seed/mode actually changes, so switching theme is instant —
/// no ColorScheme.fromSeed math on the tap path. The mode is also
/// saved (fire-and-forget, never blocking the UI) and loaded in
/// main() before the first frame, so the theme survives restarts.
class ThemeController extends ValueNotifier<ThemeSettings> {
  ThemeController() : super(const ThemeSettings());

  static const _modeKey = 'theme_mode_v1';

  ThemeData? _lightCache;
  ThemeData? _darkCache;
  String _lightKey = '';
  String _darkKey = '';

  String get _key => '${value.seed.toARGB32()}-${value.mode.name}';

  /// Load the saved mode before the first frame (call in main()).
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_modeKey);
    if (name == null) return;
    for (final m in AppThemeMode.values) {
      if (m.name == name) {
        value = value.copyWith(mode: m, amoled: m == AppThemeMode.amoled);
        return;
      }
    }
  }

  Future<void> _saveMode(AppThemeMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_modeKey, mode.name);
  }

  void setMode(AppThemeMode mode) {
    if (value.mode == mode) return;
    value = value.copyWith(mode: mode, amoled: mode == AppThemeMode.amoled);
    // Save in the background — the tap never waits for storage.
    unawaited(_saveMode(mode));
  }

  void setSeed(Color seed) => value = value.copyWith(seed: seed);

  ThemeMode get themeMode {
    switch (value.mode) {
      case AppThemeMode.light:
        return ThemeMode.light;
      case AppThemeMode.dark:
      case AppThemeMode.amoled:
        return ThemeMode.dark;
      case AppThemeMode.system:
        return ThemeMode.system;
    }
  }

  ThemeData lightTheme([Color? seedOverride]) {
    if (seedOverride == null &&
        _lightCache != null &&
        _lightKey == _key) {
      return _lightCache!;
    }
    final seed = seedOverride ?? value.seed;
    // SIGNAL LIGHT — exact, no fromSeed tinting (fromSeed made every
    // surface blue-grey). Page #FFFFFF, search/cards #F6F6F6,
    // divider #E9E9E9, text #1B1B1B, hint #848484, blue #2C6BED.
    final scheme = ColorScheme.light(
      primary: const Color(0xFF2C6BED),
      onPrimary: Colors.white,
      primaryContainer: const Color(0xFFE8EEFF),
      onPrimaryContainer: const Color(0xFF1851B4),
      secondary: const Color(0xFF2C6BED),
      onSecondary: Colors.white,
      secondaryContainer: const Color(0xFFE9E9E9),
      onSecondaryContainer: const Color(0xFF1B1B1B),
      tertiary: const Color(0xFF2C6BED),
      tertiaryContainer: const Color(0xFFE8EEFF),
      onTertiaryContainer: const Color(0xFF1851B4),
      error: const Color(0xFFD32F2F),
      onError: Colors.white,
      surface: Colors.white,
      onSurface: const Color(0xFF1B1B1B),
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: const Color(0xFFF6F6F6),
      surfaceContainer: const Color(0xFFF0F0F0),
      surfaceContainerHigh: const Color(0xFFE9E9E9),
      surfaceContainerHighest: const Color(0xFFE3E3E3),
      onSurfaceVariant: const Color(0xFF5E5E5E),
      outline: const Color(0xFFB9B9B9),
      outlineVariant: const Color(0xFFE9E9E9),
      inverseSurface: const Color(0xFF1B1B1B),
      onInverseSurface: Colors.white,
    );
    final theme = _build(scheme, seed);
    if (seedOverride == null) {
      _lightCache = theme;
      _lightKey = _key;
    }
    return theme;
  }

  ThemeData darkTheme([Color? seedOverride]) {
    if (seedOverride == null && _darkCache != null && _darkKey == _key) {
      return _darkCache!;
    }
    final seed = seedOverride ?? value.seed;
    final isAmoled = value.amoled || value.mode == AppThemeMode.amoled;
    // SIGNAL DARK — page #1B1B1B (Signal's dark canvas), surfaces
    // #232323 / #2B2B2B / #333333, divider #3B3B3B, secondary text
    // #A7AFBC, blue lifted to #6191F3 so it reads on dark.
    var scheme = ColorScheme.dark(
      primary: const Color(0xFF6191F3),
      onPrimary: Colors.white,
      primaryContainer: const Color(0xFF2B3446),
      onPrimaryContainer: const Color(0xFF9DBBF8),
      secondary: const Color(0xFF6191F3),
      onSecondary: Colors.white,
      secondaryContainer: const Color(0xFF3B3B3B),
      onSecondaryContainer: const Color(0xFFF5F5F5),
      tertiary: const Color(0xFF6191F3),
      tertiaryContainer: const Color(0xFF2B3446),
      onTertiaryContainer: const Color(0xFF9DBBF8),
      error: const Color(0xFFFF453A),
      onError: Colors.white,
      surface: const Color(0xFF1B1B1B),
      onSurface: const Color(0xFFF5F5F5),
      surfaceContainerLowest: const Color(0xFF121212),
      surfaceContainerLow: const Color(0xFF232323),
      surfaceContainer: const Color(0xFF2B2B2B),
      surfaceContainerHigh: const Color(0xFF333333),
      surfaceContainerHighest: const Color(0xFF3B3B3B),
      onSurfaceVariant: const Color(0xFFA7AFBC),
      outline: const Color(0xFF4A4A4A),
      outlineVariant: const Color(0xFF3B3B3B),
      inverseSurface: Colors.white,
      onInverseSurface: const Color(0xFF1B1B1B),
    );
    if (isAmoled) {
      // Pure-black AMOLED: surfaces must stay pure black, but cards /
      // containers need a faint lift or they vanish into the page.
      scheme = scheme.copyWith(
        surface: Colors.black,
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: const Color(0xFF0D0D0D),
        surfaceContainer: const Color(0xFF161616),
        surfaceContainerHigh: const Color(0xFF1F1F1F),
        surfaceContainerHighest: const Color(0xFF2A2A2A),
      );
    }
    final base = _build(scheme, seed);
    final theme = isAmoled
        ? base.copyWith(
            scaffoldBackgroundColor: Colors.black,
            colorScheme: scheme,
          )
        : base;
    if (seedOverride == null) {
      _darkCache = theme;
      _darkKey = _key;
    }
    return theme;
  }

  /// Readable text colour on top of a solid [background] colour:
  /// black on light colours, white on dark ones. Used for avatar
  /// initials and accent circles so light accents stay readable.
  static Color onColor(Color background) =>
      background.computeLuminance() > 0.5 ? Colors.black : Colors.white;

  ThemeData _build(ColorScheme scheme, Color seed) {
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        centerTitle: false,
      ),
      // Signal blue FAB with a white + in both themes (dark uses the
      // lifted #6191F3 from the scheme, light #2C6BED).
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: scheme.primary,
        foregroundColor: Colors.white,
      ),
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        selectedItemColor: scheme.primary,
        unselectedItemColor: scheme.onSurfaceVariant,
        type: BottomNavigationBarType.fixed,
        elevation: 0,
      ),
      // Material 3 NavigationBar: selected-indicator pill, modern
      // rounded icons, no shifting.
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surface,
        indicatorColor: scheme.primaryContainer,
        elevation: 0,
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return TextStyle(
                color: scheme.onSurface, fontWeight: FontWeight.w600);
          }
          return TextStyle(color: scheme.onSurfaceVariant);
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return IconThemeData(color: scheme.onPrimaryContainer);
          }
          return IconThemeData(color: scheme.onSurfaceVariant);
        }),
      ),
      inputDecorationTheme: InputDecorationTheme(
        // Signal search / text fields: filled grey, NO outline —
        // light #F6F6F6, dark #2B2B2B (surfaceContainerLow), pill
        // radius 24. The blue outlined pill was what looked wrong.
        filled: true,
        fillColor: scheme.surfaceContainerLow,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(24),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(24),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(24),
          borderSide: BorderSide.none,
        ),
        // Muted helper / hint text: Signal hint #848484.
        hintStyle: TextStyle(color: scheme.brightness == Brightness.dark
            ? const Color(0xFF9E9E9E)
            : const Color(0xFF848484)),
        labelStyle: TextStyle(color: scheme.onSurfaceVariant),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: scheme.surfaceContainerHighest,
        selectedColor: scheme.primaryContainer,
        labelStyle: TextStyle(color: scheme.onSurface),
      ),
      // One consistent card / list / dialog look in both themes:
      // cards lift off the page (surfaceContainerLow) instead of
      // blending into the background in dark mode.
      // In this Flutter version ThemeData takes CardThemeData /
      // DialogThemeData, not CardTheme / DialogTheme.
      cardTheme: CardThemeData(
        color: scheme.surfaceContainerLow,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: scheme.primary,
        textColor: scheme.onSurface,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: TextStyle(color: scheme.onInverseSurface),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant,
        space: 1,
      ),
      textTheme: TextTheme(
        bodySmall: TextStyle(color: scheme.onSurfaceVariant),
        bodyMedium: TextStyle(color: scheme.onSurface),
        titleMedium: TextStyle(color: scheme.onSurface),
      ),
    );
  }
}

/// Per-chat accent: only the chat header, bubbles and send button use it.
/// The other side's theme never changes (plan page 11).
ColorScheme chatScheme(BuildContext context, Color? seed) {
  if (seed == null) return Theme.of(context).colorScheme;
  final dark = Theme.of(context).brightness == Brightness.dark;
  return ColorScheme.fromSeed(
    seedColor: seed,
    brightness: dark ? Brightness.dark : Brightness.light,
  );
}
