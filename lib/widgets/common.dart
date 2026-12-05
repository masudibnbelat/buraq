import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../models/models.dart';
import '../services/builtin_avatar.dart';
import '../services/photo_image.dart';
import '../services/photo_key_service.dart';
import '../theme/app_theme.dart';
import 'responsive.dart';

/// Shared lightweight widgets: avatar, empty state, section title.
/// No package, no heavy animation — plain Material 3.
///
/// Shared avatar: photo when it loads, a built-in illustration
/// otherwise — no more initial letters (v1.9.3).
///
/// Priority (v1.1.27): saved local file [imageFile] first — that
/// is what makes inbox photos show OFFLINE — then the network
/// [imageUrl], then the assigned built-in illustration. A failed
/// file falls back to the network URL; a failed network load
/// falls back to the illustration, exactly as before.
class UserAvatar extends StatefulWidget {
  const UserAvatar({
    super.key,
    required this.name,
    required this.color,
    this.radius = 24,
    this.online = false,
    this.imageUrl,
    this.imageFile,
    this.avatarKey,
  });
  final String name;
  final Color color;
  final double radius;
  final bool online;

  /// Stable id for the deterministic illustration fallback
  /// (the username). When set, the fallback illustration is
  /// hashed from this, not from [name] — a display-name change
  /// must never change the person's DP. Defaults to [name]
  /// when the caller has no id at hand.
  final String? avatarKey;

  /// Server avatar image URL. When set and it loads, the photo is
  /// shown; when it fails (or is null) the assigned built-in
  /// illustration shows.
  final String? imageUrl;

  /// Photo file saved on this phone (AvatarCache). Wins over
  /// [imageUrl] when set — the offline path.
  final File? imageFile;

  @override
  State<UserAvatar> createState() => _UserAvatarState();
}

class _UserAvatarState extends State<UserAvatar> {
  bool _imageFailed = false;
  bool _fileFailed = false;
  VoidCallback? _keysListener;

  @override
  void initState() {
    super.initState();
    // Photo E2EE (v2.3.0): a photo key just arrived — a network
    // load that failed for lack of it deserves a fresh attempt.
    // No evict: a failed load is never cached, and a loaded one
    // is reused from the cache, so this never re-downloads.
    _keysListener = () {
      if (!mounted) return;
      if (_imageFailed) setState(() => _imageFailed = false);
    };
    PhotoKeyService.instance.keysVersion.addListener(_keysListener!);
  }

  @override
  void dispose() {
    if (_keysListener != null) {
      PhotoKeyService.instance.keysVersion.removeListener(_keysListener!);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(UserAvatar old) {
    super.didUpdateWidget(old);
    // A different photo URL gets a fresh load attempt — and the OLD
    // image is evicted from Flutter's image cache, otherwise the
    // cache (keyed by URL) keeps painting the old photo even though
    // the URL's cache-busting query changed (v1.4.12).
    if (old.imageUrl != widget.imageUrl) {
      _imageFailed = false;
      if (old.imageUrl != null) {
        try {
          PhotoNetworkImage(old.imageUrl!).evict();
        } catch (_) {}
      }
    }
    // A different saved file gets a fresh load attempt, with the
    // old file evicted too (v1.4.12: AvatarCache now writes a new
    // filename per download, so this also fires on every photo
    // change instead of silently keeping the stale file image).
    if (old.imageFile?.path != widget.imageFile?.path) {
      _fileFailed = false;
      if (old.imageFile != null) {
        try {
          FileImage(old.imageFile!).evict();
        } catch (_) {}
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final showFile = widget.imageFile != null && !_fileFailed;
    final showImage = !showFile && widget.imageUrl != null && !_imageFailed;
    final showAnyImage = showFile || showImage;
    // No photo: a built-in illustration (v1.9.3), assigned
    // deterministically from the username/id — the same user
    // always gets the same illustration, on every phone and
    // every reload. The SVG carries its own pastel circle, so
    // no background colour is needed behind it. A real photo
    // keeps the passed colour behind it as before.
    final Widget picture = showAnyImage
        ? CircleAvatar(
            radius: widget.radius,
            backgroundColor: widget.color,
            // Photo E2EE (v2.3.0): the provider decrypts an
            // encrypted photo URL before decoding it; plaintext
            // URLs load exactly as before.
            backgroundImage: showFile
                ? FileImage(widget.imageFile!)
                : PhotoNetworkImage(widget.imageUrl!),
            onBackgroundImageError: (_, __) {
              if (mounted) {
                setState(() {
                  if (showFile) {
                    _fileFailed = true;
                  } else {
                    _imageFailed = true;
                  }
                });
              }
            },
          )
        : SizedBox(
            width: widget.radius * 2,
            height: widget.radius * 2,
            child: ClipOval(
              child: SvgPicture.asset(
                builtinAvatarAssetFor(widget.avatarKey ?? widget.name),
                fit: BoxFit.cover,
              ),
            ),
          );
    return Stack(
      children: [
        picture,
        if (widget.online)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: Colors.green,
                shape: BoxShape.circle,
                border: Border.all(
                  color: Theme.of(context).scaffoldBackgroundColor,
                  width: 2,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Online presence dot (v1.5.9, shared by the chat header and the
/// Home chats list): a GREEN dot while the person is online, a grey
/// dot at reduced opacity (no pulse) while they are not.
///
/// Ring-only pulse (v1.4.38 fix for the shaking "sore nore" dot):
/// this widget is a FIXED box — the dot sits static at the
/// bottom-right corner and only the ring grows and fades around it.
/// The dot itself has no animation on its position or size. [pulse]
/// is the caller's repeating 0..1 controller (the header and Home
/// each own one); it is only read while [online] is true.
class PresenceDot extends StatelessWidget {
  const PresenceDot({
    super.key,
    required this.online,
    required this.pulse,
    this.dotSize = 13,
    this.boxSize = 25,
  });
  final bool online;
  final Animation<double> pulse;
  final double dotSize;
  final double boxSize;

  /// WhatsApp-style online green (same as the chat header).

  @override
  Widget build(BuildContext context) {
    // Centre of the dot inside the fixed box (the dot is pinned
    // to the box's bottom-right corner, so online/offline never
    // shifts it).
    final dotCentre = boxSize - dotSize / 2;
    final dot = Positioned(
      right: 0,
      bottom: 0,
      child: Container(
        width: dotSize,
        height: dotSize,
        decoration: BoxDecoration(
          color: online
              ? AppColors.onlineGreen
              : Colors.grey.withValues(alpha: 0.55),
          shape: BoxShape.circle,
          border: Border.all(
            color: Theme.of(context).scaffoldBackgroundColor,
            width: 2,
          ),
        ),
      ),
    );
    if (!online) {
      return SizedBox(
        width: boxSize,
        height: boxSize,
        child: Stack(children: [dot]),
      );
    }
    return SizedBox(
      width: boxSize,
      height: boxSize,
      child: AnimatedBuilder(
        animation: pulse,
        builder: (context, child) {
          final t = pulse.value;
          final ringSize = dotSize + 12 * t;
          return Stack(
            children: [
              // Ring only: grows and fades around the stationary
              // dot, centred on the dot's centre.
              Positioned(
                left: dotCentre - ringSize / 2,
                top: dotCentre - ringSize / 2,
                width: ringSize,
                height: ringSize,
                child: Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: AppColors.onlineGreen.withValues(
                        alpha: 0.6 * (1 - t),
                      ),
                      width: 2,
                    ),
                  ),
                ),
              ),
              child!,
            ],
          );
        },
        child: dot,
      ),
    );
  }
}

/// Chat-tile avatar (moved here from home_screen.dart, v1.8.9):
/// the contact's [UserAvatar] with the shared [PresenceDot]
/// overlaid on the DP's bottom-right corner — the SAME widget
/// the Home list and the Black Hole vault rows both use, so a
/// vault row shows presence exactly like a normal chat row.
/// The dot only renders for real 1-1 chats — never for Note to
/// self (empty username). v1.6.0: pending outgoing requests DO
/// get a dot; only the empty username is excluded. [radius] is
/// the explicit tile radius (UserAvatar's own default 24 is
/// untouched — other screens rely on it); [dotSize] is the
/// bigger home dot, with boxSize = dotSize * 2 (PresenceDot's
/// defaults are untouched — the chat header keeps dotSize 13 /
/// boxSize 25).
class PresenceAvatar extends StatelessWidget {
  const PresenceAvatar({
    super.key,
    required this.chat,
    required this.online,
    required this.pulse,
    this.radius = 24,
    this.dotSize = 13,
  });
  final ChatItem chat;
  final bool online;
  final Animation<double> pulse;
  final double radius;
  final double dotSize;

  @override
  Widget build(BuildContext context) {
    final avatar = UserAvatar(
      name: chat.name,
      color: chat.avatarColor,
      radius: radius,
      imageUrl: chat.avatarUrl,
      imageFile: chat.avatarPath != null ? File(chat.avatarPath!) : null,
      // The username is the stable key — the illustration for
      // this chat never changes when the display name does.
      avatarKey: chat.username,
    );
    // v1.6.0: only Note to self (empty username) has no dot —
    // pending requests are 1-1 chats and show the dot too.
    if (chat.username.isEmpty) return avatar;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        avatar,
        Positioned(
          right: 0,
          bottom: 0,
          child: PresenceDot(
            online: online,
            pulse: pulse,
            dotSize: dotSize,
            boxSize: dotSize * 2,
          ),
        ),
      ],
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    this.icon,
    required this.title,
    required this.subtitle,
    this.useLogo = false,
  }) : assert(icon != null || useLogo, 'EmptyState needs an icon or useLogo');
  final IconData? icon;
  final String title;
  final String subtitle;

  /// True = the big middle mark is the app's own eye logo
  /// (theme-aware, like the splash) instead of a generic icon.
  /// Used by the empty chat state (DM + group).
  final bool useLogo;

  @override
  Widget build(BuildContext context) {
    // Responsive: tighter padding on a 360px phone, text capped so it
    // never stretches edge-to-edge on a wide web window.
    final pad = Responsive.horizontalPadding(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: EdgeInsets.all(pad + 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (useLogo)
                SvgPicture.asset(
                  Theme.of(context).brightness == Brightness.dark
                      ? 'assets/app_logo_white.svg'
                      : 'assets/app_logo.svg',
                  width: 56,
                  height: 56,
                )
              else
                Icon(
                  icon,
                  size: 56,
                  color: Theme.of(context).colorScheme.primary,
                ),
              const SizedBox(height: 16),
              Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                style: Theme.of(context).textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Group photo, one source of truth (v1.8.9): the server photo
/// URL (with `?v=` version) when the group has one, else the
/// assigned built-in illustration (v1.9.3) everywhere. The chat
/// list, the inbox
/// header and the group profile all use this widget, so the three
/// places can never drift apart again — the old code rendered
/// three different things (teal + group icon in the list, teal +
/// group icon via avatarColor in the header, and a
/// primaryContainer initial-letter circle in the profile), which
/// is the "different picture in every place" bug.
class GroupAvatar extends StatefulWidget {
  const GroupAvatar({
    super.key,
    this.imageUrl,
    this.radius = 24,
    this.avatarKey,
  });
  final String? imageUrl;
  final double radius;

  /// Stable id for the deterministic illustration fallback
  /// (the group id). When no photo is set, the group shows
  /// the built-in illustration assigned to this id.
  final String? avatarKey;

  @override
  State<GroupAvatar> createState() => _GroupAvatarState();
}

class _GroupAvatarState extends State<GroupAvatar> {
  bool _imageFailed = false;
  VoidCallback? _keysListener;

  @override
  void initState() {
    super.initState();
    // Photo E2EE (v2.3.0): a group photo key just arrived — a
    // load that failed for lack of it deserves a fresh attempt.
    _keysListener = () {
      if (!mounted) return;
      if (_imageFailed) setState(() => _imageFailed = false);
    };
    PhotoKeyService.instance.keysVersion.addListener(_keysListener!);
  }

  @override
  void dispose() {
    if (_keysListener != null) {
      PhotoKeyService.instance.keysVersion.removeListener(_keysListener!);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(GroupAvatar old) {
    super.didUpdateWidget(old);
    // A different photo URL gets a fresh load attempt — and the
    // OLD image is evicted from Flutter's image cache, otherwise
    // the cache (keyed by URL) keeps painting the old photo even
    // though the URL's cache-busting query changed (same rule as
    // UserAvatar, v1.4.12).
    if (old.imageUrl != widget.imageUrl) {
      _imageFailed = false;
      if (old.imageUrl != null) {
        try {
          PhotoNetworkImage(old.imageUrl!).evict();
        } catch (_) {}
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.imageUrl == null || _imageFailed) {
      // No photo: the built-in illustration assigned to this
      // group id (v1.9.3) — the teal circle + group icon is
      // gone, same as the initial letter for users.
      return SizedBox(
        width: widget.radius * 2,
        height: widget.radius * 2,
        child: ClipOval(
          child: SvgPicture.asset(
            builtinAvatarAssetFor(widget.avatarKey ?? ''),
            fit: BoxFit.cover,
          ),
        ),
      );
    }
    return ClipOval(
      child: Image(
        // Photo E2EE (v2.3.0): the provider decrypts an encrypted
        // group photo before decoding it; plaintext photos load
        // exactly as before.
        image: PhotoNetworkImage(widget.imageUrl!),
        width: widget.radius * 2,
        height: widget.radius * 2,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) {
          // A failed load falls back to the icon on the next frame.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _imageFailed = true);
          });
          return const SizedBox.shrink();
        },
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) {
    return Padding(
      // v1.6.0: % padding — 4% of width horizontal, 2% of height
      // top, 0.8% bottom (was 16 / 20 / 16 / 8 fixed).
      padding: EdgeInsets.fromLTRB(
        Responsive.wPct(context, 0.04),
        Responsive.hPct(context, 0.02),
        Responsive.wPct(context, 0.04),
        Responsive.hPct(context, 0.008),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: Theme.of(context).colorScheme.primary,
          fontWeight: FontWeight.bold,
          // v1.6.0: % size — 4.2% of width (15 on a 360px phone),
          // capped at 17.
          fontSize: math.min(Responsive.wPct(context, 0.042), 17.0),
        ),
      ),
    );
  }
}

/// Persistent "current call" banner (v1.4.12): while a call is
/// active (calling / ringing / connected), Home and the inbox show
/// this green pill — peer name + live elapsed time — so the user
/// always sees the call is ongoing. Tapping it returns to the live
/// call screen; the call itself is never ended by leaving it.
class CurrentCallBanner extends StatelessWidget {
  const CurrentCallBanner({
    super.key,
    required this.peerName,
    required this.elapsed,
    required this.onTap,
  });
  final String peerName;
  final Duration elapsed;
  final VoidCallback onTap;

  String _format(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: AppColors.callChipGreen,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            children: [
              const Icon(Icons.call_rounded, color: Colors.white, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'On call with $peerName',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                _format(elapsed),
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                  fontSize: 14,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 6),
              const Icon(
                Icons.keyboard_arrow_up_rounded,
                color: Colors.white,
                size: 20,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

void showInfoSnack(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
  );
}

/// Themed top toast (v1.6.1, copy feedback only): a floating pill
/// that slides down from the top (under the status bar / SafeArea)
/// and slides back up after ~2 s. Overlay-based, so it works
/// above bottom sheets and the keyboard — the old bottom SnackBar
/// sat under the selection bar / composer and looked like a black
/// slab. Theme-aware surface + onSurface text, green check icon,
/// % sizes, side margins like a modern toast. Only the COPY
/// toasts use this — every other SnackBar stays as it is.
void showTopToast(BuildContext context, String message) {
  final overlay = Overlay.of(context);
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _TopToast(
      message: message,
      onDone: () {
        if (entry.mounted) entry.remove();
      },
    ),
  );
  overlay.insert(entry);
}

class _TopToast extends StatefulWidget {
  const _TopToast({required this.message, required this.onDone});
  final String message;
  final VoidCallback onDone;

  @override
  State<_TopToast> createState() => _TopToastState();
}

class _TopToastState extends State<_TopToast>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 250),
  );

  @override
  void initState() {
    super.initState();
    _ctrl.forward();
    // Dismiss after ~2 s: reverse first, then remove the entry.
    Future.delayed(const Duration(milliseconds: 2000), () async {
      if (!mounted) return;
      await _ctrl.reverse();
      if (mounted) widget.onDone();
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Positioned(
      top: MediaQuery.of(context).padding.top + Responsive.hPct(context, 0.012),
      left: Responsive.wPct(context, 0.05),
      right: Responsive.wPct(context, 0.05),
      child: SafeArea(
        bottom: false,
        child: AnimatedBuilder(
          animation: _ctrl,
          builder: (context, child) {
            final t = Curves.easeOut.transform(_ctrl.value);
            return Opacity(
              opacity: t,
              child: Transform.translate(
                offset: Offset(0, -Responsive.hPct(context, 0.05) * (1 - t)),
                child: child,
              ),
            );
          },
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: Responsive.wPct(context, 0.04),
                vertical: Responsive.hPct(context, 0.016),
              ),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: scheme.outlineVariant, width: 1),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.18),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.check_circle_rounded,
                    size: math.min(Responsive.wPct(context, 0.055), 22.0),
                    color: AppColors.onlineGreen,
                  ),
                  SizedBox(width: Responsive.wPct(context, 0.025)),
                  Flexible(
                    child: Text(
                      widget.message,
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                        fontSize: math.min(
                          Responsive.wPct(context, 0.042),
                          16.0,
                        ),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showInfoDialog(BuildContext context, String title, String body) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

/// Quick press feedback (v1.6.1): scales the child to 0.97 while
/// pressed, back on release — light (one 120 ms AnimatedScale, no
/// controller), used by the Forward / chat-menu / delete sheets so
/// a tap feels alive on top of the InkWell ripple. [enabled] false
/// returns the child untouched (disabled rows must not react).
class PressScale extends StatefulWidget {
  const PressScale({super.key, required this.child, this.enabled = true});
  final Widget child;
  final bool enabled;

  @override
  State<PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<PressScale> {
  var _pressed = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return GestureDetector(
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      child: AnimatedScale(
        scale: _pressed ? 0.97 : 1,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}

/// Staggered entrance (v1.4.5): fades in and slides up a little,
/// starting after [delay]. Used by the New chat / New group sheets
/// and the group-create screen — each block pops in one after
/// another instead of appearing all at once.
class SlideFadeIn extends StatefulWidget {
  const SlideFadeIn({super.key, required this.delay, required this.child});
  final Duration delay;
  final Widget child;

  @override
  State<SlideFadeIn> createState() => _SlideFadeInState();
}

class _SlideFadeInState extends State<SlideFadeIn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 350),
  );

  @override
  void initState() {
    super.initState();
    Future.delayed(widget.delay, () {
      if (mounted) _ctrl.forward();
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, child) {
        final t = Curves.easeOut.transform(_ctrl.value);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, 16 * (1 - t)),
            child: child,
          ),
        );
      },
      child: widget.child,
    );
  }
}
