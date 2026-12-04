// Location: lib/widgets/pill_button.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'responsive.dart';

/// ONE pill button for the whole app (v1.6.10, v1.7.0).
///
/// The user asked for this directly: every pill-shaped action
/// button kept being designed again per screen (selection bar,
/// update dialog, invite sheet, …), so each one drifted — the
/// selection bar ended up with large empty gaps because its
/// buttons were text-sized with spaceEvenly, while other screens
/// had their own paddings, heights and reds. Now there is one
/// component and one design: edit it here and every pill in the
/// app changes together. It is called from every place in the
/// app that needs a pill button (selection bar, update dialog,
/// invite/share sheets, QR modals, Leave group, auth/recovery/
/// welcome/group-create primary actions, call accept/decline,
/// gallery send/preview, story and share actions, dialog
/// confirm actions — see the per-file notes in the v1.7.0
/// report for the full list).
///
/// % SIZES ARE MANDATORY HERE (v1.7.0, user order): height,
/// padding, icon size, font size, radius and gaps are ALL
/// computed from the screen size via [Responsive] (wPct/hPct,
/// capped like the rest of the app). The ONLY fixed pixel size
/// in this file is the 1px hairline outline border. Callers
/// may pass their own % values for [iconSize]/[labelSize];
/// when they do not, the % defaults below are used. [large]
/// is the big full-width action height (Send request, Leave
/// group, auth submit) — also a % of screen height, capped.
///
/// Variants (the only colours a pill may have):
/// * [BuraqPillVariant.neutral] — theme surface, highest, + a
///   1px outline, so the pill lifts off the background in both
///   themes (v1.6.9 contrast fix). Never green/red.
/// * [BuraqPillVariant.danger] — dark red [AppColors.deleteRed],
///   white text/icon (Delete, Leave group, Remove).
/// * [BuraqPillVariant.success] — green [AppColors.actionGreen],
///   white text/icon (Edit, Install, Join).
/// * [BuraqPillVariant.primary] — deep blue
///   [AppColors.ownBubble], white text/icon (Update, Share,
///   Send request, Save-style primary actions).
///
/// The label never truncates: it is wrapped in a scale-down
/// FittedBox, so a long label shrinks instead of becoming
/// "Del…". [expanded] wraps the pill in an [Expanded] (use it
/// for the rows that must fill their width — the selection bar
/// is equal-flex Expanded pills with only ~8px gaps, v1.6.10);
/// [fullWidth] stretches a standalone pill (dialog / sheet
/// primary actions). [busy] shows a spinner in place of the
/// icon and disables the button.
///
/// Deliberately NOT used for: round icon+label buttons
/// (profile Message/Audio/Video — a different shape, and the
/// gallery's round send button), icon-only buttons, switches,
/// text links (e.g. "Forgot password?", "Start again" — those
/// are links, not buttons), the low-emphasis Hide/Close
/// dismiss TextButtons, and AlertDialog Cancel buttons (a
/// quiet text action next to a pill confirm — turning Cancel
/// into a pill in every dialog would make every dialog shout;
/// the confirm/save side IS a pill).
enum BuraqPillVariant { neutral, danger, success, primary }

class BuraqPillButton extends StatelessWidget {
  const BuraqPillButton({
    super.key,
    this.icon,
    required this.label,
    required this.onPressed,
    this.variant = BuraqPillVariant.primary,
    this.expanded = false,
    this.fullWidth = false,
    this.large = false,
    this.iconSize,
    this.labelSize,
    this.busy = false,
  });

  /// Optional leading icon. Null = text-only pill.
  final IconData? icon;

  /// Button label — never truncates (scale-down FittedBox).
  final String label;

  /// Null disables the pill.
  final VoidCallback? onPressed;

  final BuraqPillVariant variant;

  /// Wrap in [Expanded] — for pills in a Row that must fill it.
  final bool expanded;

  /// Stretch to the full available width (standalone pills).
  final bool fullWidth;

  /// Big action height (Send request, Leave group, auth
  /// submit): ~6.5% of screen height, capped 48–56.
  final bool large;

  /// Icon size in px, when the caller passes one — callers
  /// pass % values (see the selection bar). Null = the %
  /// default below (5.5% of width, capped at 22).
  final double? iconSize;

  /// Label font size in px, when the caller passes one —
  /// callers pass % values. Null = the % default below (3.8%
  /// of width, capped at 14).
  final double? labelSize;

  /// Show a spinner instead of the icon and disable the pill.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // % sizes (v1.7.0): everything from the screen size.
    // On a 360x800 phone: icon 20, label 14, height 44
    // (large 52), radius 20, horizontal padding 12.
    final resolvedIconSize =
        iconSize ?? math.min(Responsive.wPct(context, 0.055), 22.0);
    // Large pills (big CTAs) also get a bigger label: 4.7% of
    // width, capped at 17 — the auth/recovery submit buttons
    // were 17 semibold before, and the pill must not shrink them.
    final resolvedLabelSize =
        labelSize ??
        (large
            ? math.min(Responsive.wPct(context, 0.047), 17.0)
            : math.min(Responsive.wPct(context, 0.038), 14.0));
    final height = large
        ? Responsive.hPct(context, 0.065).clamp(48.0, 56.0).toDouble()
        : Responsive.hPct(context, 0.055).clamp(40.0, 48.0).toDouble();
    final radius = math.min(Responsive.wPct(context, 0.055), 20.0);
    final horizontalPadding = math.min(Responsive.wPct(context, 0.033), 16.0);
    final verticalPadding = math.min(Responsive.hPct(context, 0.015), 14.0);
    final spinnerSize = math.min(Responsive.wPct(context, 0.05), 20.0);
    final Color background;
    final Color foreground;
    final BorderSide? side;
    switch (variant) {
      case BuraqPillVariant.neutral:
        background = scheme.surfaceContainerHighest;
        foreground = scheme.onSurface;
        // The ONLY fixed pixel size in this file: the 1px
        // hairline outline (v1.7.0 % rule allows hairlines).
        side = BorderSide(color: scheme.outline, width: 1);
      case BuraqPillVariant.danger:
        background = AppColors.deleteRed;
        foreground = scheme.onError;
        side = null;
      case BuraqPillVariant.success:
        background = AppColors.actionGreen;
        foreground = Colors.white;
        side = null;
      case BuraqPillVariant.primary:
        background = AppColors.ownBubble;
        foreground = Colors.white;
        side = null;
    }
    final style = FilledButton.styleFrom(
      backgroundColor: background,
      foregroundColor: foreground,
      padding: EdgeInsets.symmetric(
        horizontal: horizontalPadding,
        vertical: verticalPadding,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: side ?? BorderSide.none,
      ),
      minimumSize: Size(0, height),
    );
    final labelWidget = FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        label,
        style: TextStyle(fontSize: resolvedLabelSize),
        maxLines: 1,
        softWrap: false,
      ),
    );
    final Widget button;
    if (busy) {
      button = FilledButton.icon(
        onPressed: null,
        icon: SizedBox(
          width: spinnerSize,
          height: spinnerSize,
          child: CircularProgressIndicator(strokeWidth: 2, color: foreground),
        ),
        label: labelWidget,
        style: style,
      );
    } else if (icon != null) {
      button = FilledButton.icon(
        onPressed: onPressed,
        icon: Icon(icon, size: resolvedIconSize),
        label: labelWidget,
        style: style,
      );
    } else {
      button = FilledButton(
        onPressed: onPressed,
        style: style,
        child: labelWidget,
      );
    }
    Widget result = button;
    if (fullWidth) {
      result = SizedBox(width: double.infinity, child: result);
    }
    if (expanded) {
      result = Expanded(child: result);
    }
    return result;
  }
}
