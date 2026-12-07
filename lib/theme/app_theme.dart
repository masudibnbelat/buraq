import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AppThemeMode { system, light, dark, amoled }

class ThemeSettings {
  const ThemeSettings({
    // Fresh install opens LIGHT (user request, 2026-12-05): no saved
    // preference yet means explicit light, not system — the phone's
    // dark mode must not make a first install open dark. A saved
    // choice (ThemeController.load) always wins over this default.
    this.mode = AppThemeMode.light,
    // Signal blue — one colour for the whole app, no presets.
    // 2026-12-05: blue #0079FF (user-picked; was #0073E7).
    this.seed = AppColors.appBlue,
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

/// Every colour in the app, in one place (v1.6.21).
///
/// HOW TO CHANGE A COLOUR: edit the constant here — nowhere else.
/// No file outside this one may contain a hardcoded `Color(0xFF…)`
/// literal. (The only exceptions are one-off overlay opacities, noted
/// at their call sites.) Light and dark variants live side by side,
/// so changing one theme's colour never silently shifts the other.
/// Two constants may share a value on purpose (e.g. [tickBlue] and
/// [appBlue]) — they are separate names so they can diverge later.
class AppColors {
  // -- Brand ---------------------------------------------------------
  /// App blue — kept for the few places the deep blue cannot go
  /// (v1.6.9: no longer the light primary — [ownBubble] is).
  static const Color appBlue = Color(0xFF0079FF);

  /// App blue for dark surfaces (dark-theme primary, splash
  /// spinner) — same #0079FF as light (2026-12-05, user-picked).
  static const Color appBlueDark = Color(0xFF0079FF);

  /// Seen-tick blue — the checks inside the filled tick discs
  /// (2026-12-05: #0079FF, the same blue as [ownBubble]; on the
  /// white discs it reads ~4.1:1).
  static const Color tickBlue = Color(0xFF0079FF);

  /// Sent / delivered tick grey — white at 55% opacity.
  static const Color tickSentGrey = Color(0x8CFFFFFF);

  /// No-DP avatar background — dark mode (light mode uses [appBlue]).
  static const Color avatarNoDpDark = Color(0xFF0079FF);

  /// Own-message bubble — user-picked #0079FF (2026-12-05; was
  /// #2D36EF). Rendered EXACTLY, in both themes, with white text
  /// (contrast ~4.1:1). No darkening lerp any more — the 1.4.34
  /// 12%-towards-black lerp is gone for the own bubble.
  static const Color ownBubble = Color(0xFF0079FF);

  /// App blue (the pre-1.4.5 primary) — kept for reference only
  /// (v1.6.9: the FAB + filter pills now use [ownBubble] instead,
  /// so there is one blue in the UI).
  static const Color deepBlue = Color(0xFF0079FF);

  /// Amber filter pill when a filter has pending requests.
  static const Color requestAmber = Color(0xFFB45309);

  /// Story ring gradient, teal end (with [appBlue] as the start).
  static const Color storyGradientTeal = Color(0xFF00897B);

  /// Text-story background (v2.6.4): the ONE gradient every
  /// text-story surface uses — the composer sheet, the story
  /// card and the full-screen viewer. The sheet used to rotate
  /// through five hardcoded pastel pairs (purple/pink/cyan…)
  /// that matched nothing in the theme; the posted card already
  /// used this pair, so the composer previewed a colour the
  /// story never kept. One theme pair everywhere now — no
  /// hardcoded hex in the story flow.
  static const List<Color> textStoryGradient = [
    ownBubble,
    storyGradientTeal,
  ];

  // -- Chat ----------------------------------------------------------
  /// Other side's bubble in dark mode.
  static const Color otherBubbleDark = Color(0xFF262626);

  /// Light-mode chat background (purple).
  static const Color chatBackgroundLight = Color(0xFFE7DFF5);

  /// Quote sender-name green — dark mode.
  static const Color quoteGreenDark = Color(0xFF66BB6A);

  /// Quote sender-name green — light mode.
  static const Color quoteGreenLight = Color(0xFF166534);

  // -- Surfaces ------------------------------------------------------
  /// Dark page surface — dark chat / splash / call background.
  static const Color pageDark = Color(0xFF1B1B1B);

  /// Light-mode text — same value as [pageDark], separate name.
  static const Color textDark = Color(0xFF1B1B1B);

  /// Dark-mode text.
  static const Color textLight = Color(0xFFF5F5F5);

  /// Dark tile / container surface (camera-off tile, group tile,
  /// dark input fill).
  static const Color surfaceDark = Color(0xFF2B2B2B);

  /// Light input fill / surface low.
  static const Color surfaceLightLow = Color(0xFFF6F6F6);

  /// Light surface.
  static const Color surfaceLight = Color(0xFFF0F0F0);

  /// Light surface high / divider.
  static const Color surfaceLightHigh = Color(0xFFE9E9E9);

  /// Light surface highest.
  static const Color surfaceLightHighest = Color(0xFFE3E3E3);

  /// Light muted text.
  static const Color mutedLight = Color(0xFF5E5E5E);

  /// Light outline.
  static const Color outlineLight = Color(0xFFB9B9B9);

  /// Light error red.
  static const Color errorLight = Color(0xFFD32F2F);

  /// Light primary container (blue tint).
  static const Color primaryContainerLight = Color(0xFFDBE6FF);

  /// Light on-primary-container (blue text on the tint).
  static const Color onPrimaryContainerLight = Color(0xFF0079FF);

  /// Dark surface lowest.
  static const Color surfaceDarkLowest = Color(0xFF121212);

  /// Dark surface low.
  static const Color surfaceDarkLow = Color(0xFF232323);

  /// Dark surface high.
  static const Color surfaceDarkHigh = Color(0xFF333333);

  /// Dark surface highest (also dark secondary container + outline
  /// variant).
  static const Color surfaceDarkHighest = Color(0xFF3B3B3B);

  /// Dark muted text.
  static const Color mutedDark = Color(0xFFA7AFBC);

  /// Dark outline.
  static const Color outlineDark = Color(0xFF4A4A4A);

  /// Dark error red.
  static const Color errorDark = Color(0xFFFF453A);

  /// Dark primary container (blue-grey tint).
  static const Color primaryContainerDark = Color(0xFF2B3446);

  /// Dark on-primary-container (pale blue text on the tint).
  static const Color onPrimaryContainerDark = Color(0xFF9DBBF8);

  /// Hint text — dark mode.
  static const Color hintDark = Color(0xFF9E9E9E);

  /// Hint text — light mode.
  static const Color hintLight = Color(0xFF848484);

  /// AMOLED surface low.
  static const Color amoledLow = Color(0xFF0D0D0D);

  /// AMOLED surface.
  static const Color amoledSurface = Color(0xFF161616);

  /// AMOLED surface high.
  static const Color amoledHigh = Color(0xFF1F1F1F);

  /// AMOLED surface highest.
  static const Color amoledHighest = Color(0xFF2A2A2A);

  // -- Status --------------------------------------------------------
  /// The one success green (v1.8.4): "Latest version",
  /// "Download complete", username-available — was `Colors.green`
  /// literals scattered around; now one variable, same value.
  static const Color success = Color(0xFF4CAF50);

  /// Online presence green.
  static const Color onlineGreen = Color(0xFF25D366);

  /// Green action buttons (Edit / Copy, Install).
  static const Color actionGreen = Color(0xFF388E3C);

  /// Return-to-call banner green.
  static const Color callChipGreen = Color(0xFF1B7A3D);

  /// Call notification action — Answer.
  static const Color answerGreen = Color(0xFF4CAF50);

  /// Call notification action — Decline.
  static const Color declineRed = Color(0xFFF44336);

  /// Destructive red — delete buttons / cards.
  static const Color deleteRed = Color(0xFFB71C1C);

  // -- Gradients / sheets --------------------------------------------
  /// App-lock aurora gradient, dark start.
  static const Color gradientCharcoal = Color(0xFF141416);

  /// Call background gradient, dark end.
  static const Color gradientBlack = Color(0xFF101012);

  /// Call bottom-sheet background.
  static const Color sheetDark = Color(0xFF242424);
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
    if (seedOverride == null && _lightCache != null && _lightKey == _key) {
      return _lightCache!;
    }
    final seed = seedOverride ?? value.seed;
    // SIGNAL LIGHT — exact, no fromSeed tinting (fromSeed made every
    // surface blue-grey). Page #FFFFFF, search/cards #F6F6F6,
    // divider #E9E9E9, text #1B1B1B, hint #848484, blue #0079FF
    // (the ONE blue — AppColors.ownBubble — is the light-theme
    // primary, so every scheme.primary accent in light mode is the
    // same blue as the own bubbles).
    final scheme = ColorScheme.light(
      primary: AppColors.ownBubble,
      onPrimary: Colors.white,
      primaryContainer: AppColors.primaryContainerLight,
      onPrimaryContainer: AppColors.onPrimaryContainerLight,
      secondary: AppColors.ownBubble,
      onSecondary: Colors.white,
      secondaryContainer: AppColors.surfaceLightHigh,
      onSecondaryContainer: AppColors.textDark,
      tertiary: AppColors.ownBubble,
      tertiaryContainer: AppColors.primaryContainerLight,
      onTertiaryContainer: AppColors.onPrimaryContainerLight,
      error: AppColors.errorLight,
      onError: Colors.white,
      surface: Colors.white,
      onSurface: AppColors.textDark,
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: AppColors.surfaceLightLow,
      surfaceContainer: AppColors.surfaceLight,
      surfaceContainerHigh: AppColors.surfaceLightHigh,
      surfaceContainerHighest: AppColors.surfaceLightHighest,
      onSurfaceVariant: AppColors.mutedLight,
      outline: AppColors.outlineLight,
      outlineVariant: AppColors.surfaceLightHigh,
      inverseSurface: AppColors.textDark,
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
    // #A7AFBC, blue #0079FF in both themes (user-picked 2026-12-05).
    var scheme = ColorScheme.dark(
      primary: AppColors.appBlueDark,
      onPrimary: Colors.white,
      primaryContainer: AppColors.primaryContainerDark,
      onPrimaryContainer: AppColors.onPrimaryContainerDark,
      secondary: AppColors.appBlueDark,
      onSecondary: Colors.white,
      secondaryContainer: AppColors.surfaceDarkHighest,
      onSecondaryContainer: AppColors.textLight,
      tertiary: AppColors.appBlueDark,
      tertiaryContainer: AppColors.primaryContainerDark,
      onTertiaryContainer: AppColors.onPrimaryContainerDark,
      error: AppColors.errorDark,
      onError: Colors.white,
      surface: AppColors.pageDark,
      onSurface: AppColors.textLight,
      surfaceContainerLowest: AppColors.surfaceDarkLowest,
      surfaceContainerLow: AppColors.surfaceDarkLow,
      surfaceContainer: AppColors.surfaceDark,
      surfaceContainerHigh: AppColors.surfaceDarkHigh,
      surfaceContainerHighest: AppColors.surfaceDarkHighest,
      onSurfaceVariant: AppColors.mutedDark,
      outline: AppColors.outlineDark,
      outlineVariant: AppColors.surfaceDarkHighest,
      inverseSurface: Colors.white,
      onInverseSurface: AppColors.textDark,
    );
    if (isAmoled) {
      // Pure-black AMOLED: surfaces must stay pure black, but cards /
      // containers need a faint lift or they vanish into the page.
      scheme = scheme.copyWith(
        surface: Colors.black,
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: AppColors.amoledLow,
        surfaceContainer: AppColors.amoledSurface,
        surfaceContainerHigh: AppColors.amoledHigh,
        surfaceContainerHighest: AppColors.amoledHighest,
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
      // Blue FAB with a white + in both themes (#0079FF in both
      // themes since 2026-12-05).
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
              color: scheme.onSurface,
              fontWeight: FontWeight.w600,
            );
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
        hintStyle: TextStyle(
          color: scheme.brightness == Brightness.dark
              ? AppColors.hintDark
              : AppColors.hintLight,
        ),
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
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: TextStyle(color: scheme.onInverseSurface),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      dividerTheme: DividerThemeData(color: scheme.outlineVariant, space: 1),
      textTheme: TextTheme(
        bodySmall: TextStyle(color: scheme.onSurfaceVariant),
        bodyMedium: TextStyle(color: scheme.onSurface),
        titleMedium: TextStyle(color: scheme.onSurface),
      ),
    );
  }
}

/// Per-chat colour scheme (v1.1.35): there is NO per-chat accent
/// any more — the feature was removed. Every chat uses the app
/// theme's default blue (#0079FF in both themes since 2026-12-05).
/// This helper stays so call sites read one place, and so a
/// previously saved custom accent can never leak back in.
ColorScheme chatScheme(BuildContext context) => Theme.of(context).colorScheme;
