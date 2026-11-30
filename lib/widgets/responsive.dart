import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Responsive helpers — Flutter only, no new dependencies.
///
/// Breakpoints (task spec):
///   phone  < 600px wide
///   tablet 600–900px
///   wide web > 900px
///
/// Targets checked against: 360x640 (small phone), 768x1024 (tablet),
/// 1280x800 (wide web). Nothing here changes features, colours or the
/// Material 3 theme — it only constrains width, padding and overflow.
class Responsive {
  static const double phoneMax = 600;
  static const double tabletMax = 900;

  static double widthOf(BuildContext context) =>
      MediaQuery.sizeOf(context).width;

  static double heightOf(BuildContext context) =>
      MediaQuery.sizeOf(context).height;

  /// % sizing: a fraction of the screen width / height, so layouts
  /// never break on a small phone or a wide web window. Prefer these
  /// over fixed pixel sizes for anything that sizes a component
  /// (avatars, media previews, gaps between sections).
  /// Example: wPct(context, 0.14) = 14% of screen width.
  static double wPct(BuildContext context, double fraction) =>
      widthOf(context) * fraction;

  static double hPct(BuildContext context, double fraction) =>
      heightOf(context) * fraction;

  static bool isPhone(BuildContext context) => widthOf(context) < phoneMax;

  static bool isTablet(BuildContext context) {
    final w = widthOf(context);
    return w >= phoneMax && w < tabletMax;
  }

  static bool isWide(BuildContext context) => widthOf(context) >= tabletMax;

  /// Horizontal page padding: tighter on very small phones, roomier
  /// on tablet / wide screens.
  static double horizontalPadding(BuildContext context) {
    final w = widthOf(context);
    if (w < 360) return 12;
    if (w < phoneMax) return 16;
    return 24;
  }

  /// Width of the centred content column on wide screens. The value
  /// passed in (600–800) is the cap; on phones the full width is used.
  static double contentWidth(BuildContext context, double maxWidth) =>
      math.min(widthOf(context), maxWidth);

  /// Chat bubble cap: a fraction of the (centred) content width, never
  /// wider than 560px — so on a 1280px web window a bubble is not
  /// 960px wide, and on a 360px phone it is ~270px.
  static double bubbleMaxWidth(BuildContext context) {
    final w = widthOf(context);
    final content = w > tabletMax ? 800.0 : w;
    return math.min(content * 0.78, 560);
  }

  /// Media preview inside a bubble: fits the bubble, never a fixed
  /// 200px that overflows a narrow bubble.
  static double bubbleMediaWidth(BuildContext context) {
    final w = widthOf(context);
    return math.min(220, math.max(140, w * 0.52));
  }

  /// Media preview height: 17% of screen height, clamped so it is
  /// never a fixed 140px that looks tiny on a tablet or huge on a
  /// small phone.
  static double bubbleMediaHeight(BuildContext context) {
    final h = heightOf(context);
    return math.min(180, math.max(120, h * 0.17));
  }

  /// Avatar radius as % of screen width (capped): 13% of a 360px
  /// phone is ~47px, 13% of a 1280px window would be huge, so cap it.
  static double avatarRadiusPct(BuildContext context, double maxRadius) {
    final r = widthOf(context) * 0.13;
    return math.min(maxRadius, math.max(36, r));
  }

  /// Avatar radius that scales down a little on very small phones.
  static double avatarRadius(BuildContext context, double radius) {
    if (widthOf(context) < 360) return radius * 0.8;
    return radius;
  }
}

/// Centres [child] on wide screens with a max width and adaptive side
/// padding. On phones it simply fills the width (with the adaptive
/// padding). Safe for ListView / SingleChildScrollView / Column
/// children: it uses Align(topCenter) so scrollables keep a bounded
/// height and Expanded children inside a Column still work.
class ResponsiveCenter extends StatelessWidget {
  const ResponsiveCenter({
    super.key,
    required this.child,
    this.maxWidth = 720,
    this.padding,
  });

  final Widget child;

  /// Cap for the centred column. Use ~560–600 for auth/recovery,
  /// ~720 for lists/settings/search/profile, ~800 for chat.
  final double maxWidth;

  /// Override the adaptive horizontal padding (null = adaptive).
  final double? padding;

  @override
  Widget build(BuildContext context) {
    final pad = padding ?? Responsive.horizontalPadding(context);
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: pad),
          child: child,
        ),
      ),
    );
  }
}

/// A horizontally scrollable row that never overflows: on narrow
/// screens its children scroll instead of clipping. Use for toolbars
/// and chip rows that are too wide for a 360px phone.
class ScrollableRow extends StatelessWidget {
  const ScrollableRow({
    super.key,
    required this.children,
    this.spacing = 8,
    this.padding = EdgeInsets.zero,
  });

  final List<Widget> children;
  final double spacing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: padding,
      child: Row(
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) SizedBox(width: spacing),
            children[i],
          ],
        ],
      ),
    );
  }
}
