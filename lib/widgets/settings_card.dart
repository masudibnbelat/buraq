// Location: lib/widgets/settings_card.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'responsive.dart';

/// One row inside a [SettingsCard] (v1.8.4): just values, no
/// layout code — the caller sets the values and the card does
/// the design. [icon] draws the standard tinted tile; [leading]
/// replaces the tile with a custom widget (the About row's bare
/// logo) in the same tile-sized box, so the divider indent stays
/// aligned. [danger] gives the row an error-tinted tile + error
/// title (Log out). Sizes are % of the screen, capped — no
/// fixed px anywhere. All colours come from the theme
/// [ColorScheme] via variables, never literals.
class SettingsCardRow {
  const SettingsCardRow({
    this.icon,
    this.leading,
    required this.title,
    this.subtitle,
    this.titleSize,
    this.subtitleSize,
    this.trailing,
    this.onTap,
    this.danger = false,
  });

  final IconData? icon;
  final Widget? leading;
  final String title;
  final String? subtitle;

  /// Optional font-size overrides (the About row's name/version
  /// are smaller than a normal row: 14 / 11). Null = standard
  /// row sizes (17 / 14, % of width, capped).
  final double? titleSize;
  final double? subtitleSize;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool danger;
}

/// Reusable settings group card (v1.8.4): the rows of one
/// section in a single rounded card, separated by hairline
/// dividers that start after the icon tile (not edge to edge).
/// Replaces the private `_row` + `_group` helpers that used to
/// live inside SettingsScreen — any screen can now call
/// `SettingsCard(rows: [...])` instead of re-designing the
/// same card. Row vertical padding is 1.6% of screen height
/// (v1.8.4: was 1.2% — the cards were a touch cramped).
class SettingsCard extends StatelessWidget {
  const SettingsCard({super.key, required this.rows});

  final List<SettingsCardRow> rows;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pad = Responsive.horizontalPadding(context);
    final tileSize = Responsive.wPct(
      context,
      0.13,
    ).clamp(48.0, 56.0).toDouble();
    final dividerIndent =
        Responsive.wPct(context, 0.04) +
        tileSize +
        Responsive.wPct(context, 0.035);
    final children = <Widget>[];
    for (var i = 0; i < rows.length; i++) {
      children.add(_SettingsCardRowView(row: rows[i], tileSize: tileSize));
      if (i < rows.length - 1) {
        children.add(
          Divider(
            height: 1,
            thickness: 1,
            indent: dividerIndent,
            endIndent: Responsive.wPct(context, 0.04),
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        );
      }
    }
    return Card(
      margin: EdgeInsets.fromLTRB(pad, 0, pad, Responsive.hPct(context, 0.008)),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant, width: 0.5),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}

class _SettingsCardRowView extends StatelessWidget {
  const _SettingsCardRowView({required this.row, required this.tileSize});

  final SettingsCardRow row;
  final double tileSize;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tileColor = row.danger
        ? scheme.errorContainer
        : scheme.primaryContainer;
    final tileIconColor = row.danger
        ? scheme.onErrorContainer
        : scheme.onPrimaryContainer;
    final titleSize =
        row.titleSize ?? math.min(Responsive.wPct(context, 0.045), 17.0);
    final subtitleSize =
        row.subtitleSize ?? math.min(Responsive.wPct(context, 0.036), 14.0);
    return InkWell(
      onTap: row.onTap,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: Responsive.wPct(context, 0.04),
          // v1.8.4: 1.2% -> 1.6% of height — cards a touch
          // taller, as the user asked (screenshot 2026-12-04).
          vertical: Responsive.hPct(context, 0.016),
        ),
        child: Row(
          children: [
            if (row.leading != null)
              SizedBox(width: tileSize, height: tileSize, child: row.leading)
            else
              Container(
                width: tileSize,
                height: tileSize,
                decoration: BoxDecoration(
                  color: tileColor,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(
                  row.icon,
                  size: tileSize * 0.52,
                  color: tileIconColor,
                ),
              ),
            SizedBox(width: Responsive.wPct(context, 0.035)),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    row.title,
                    style: TextStyle(
                      fontSize: titleSize,
                      fontWeight: FontWeight.w600,
                      color: row.danger ? scheme.error : scheme.onSurface,
                    ),
                  ),
                  if (row.subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      row.subtitle!,
                      style: TextStyle(
                        fontSize: subtitleSize,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (row.trailing != null) ...[
              SizedBox(width: Responsive.wPct(context, 0.02)),
              row.trailing!,
            ],
          ],
        ),
      ),
    );
  }
}
