import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/app_lock_service.dart';
import '../widgets/responsive.dart';

/// App-lock screens — password ONLY. No fingerprint, no phone lock,
/// no "use login password" option. The login password never opens
/// this screen; only the custom app-lock password does.
///
/// Design: iPhone / Cloud-AI style — aurora gradient on off-black
/// (never pure black), glass lock medallion, iPhone-style PIN digit
/// boxes with a hidden input field, gradient button with a soft glow.
/// The PIN has no max length: the box row starts at 4 boxes and grows
/// as more digits are typed (up to 8 shown at once).
enum AppLockMode {
  /// Full-screen gate shown over Home on launch / return from background.
  unlock,

  /// First-time setup: enter + confirm a new password (min 4 chars).
  setup,

  /// Ask the CURRENT password before changing or turning the lock off.
  verify,
}

class AppLockScreen extends StatefulWidget {
  const AppLockScreen({
    super.key,
    required this.mode,
    required this.onSuccess,
    this.title,
  });
  final AppLockMode mode;
  final VoidCallback onSuccess;
  final String? title;

  @override
  State<AppLockScreen> createState() => _AppLockScreenState();
}

class _AppLockScreenState extends State<AppLockScreen> {
  final _passCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  final _passFocus = FocusNode();
  final _confirmFocus = FocusNode();
  bool _obscure = true;
  bool _busy = false;
  String? _error;
  int _lockoutLeft = 0;
  Timer? _timer;
  Timer? _autoTimer;

  @override
  void initState() {
    super.initState();
    _passCtrl.addListener(_onPinChanged);
    _confirmCtrl.addListener(_onPinChanged);
    _passFocus.addListener(_onPinChanged);
    _confirmFocus.addListener(_onPinChanged);
    _refreshLockout();
    // Open the keyboard after the 380ms entrance animation, not during
    // it — a show request sent mid-animation is dropped by Android.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(milliseconds: 450), () {
        if (mounted) _showKeyboard(_passFocus);
      });
    });
  }

  /// Forces the keyboard open for [node], even when it already has
  /// focus. requestFocus() alone is a no-op when the node is already
  /// focused — autofocus gives the PIN field focus on open, and that
  /// first show request is lost during the entrance animation, so
  /// tapping the boxes afterwards did nothing and the keyboard never
  /// appeared (seen on his realme 7 Pro). The explicit TextInput.show
  /// re-issues the request, so taps work even with focus already held.
  void _showKeyboard(FocusNode node) {
    if (_lockoutLeft > 0) return;
    node.requestFocus();
    SystemChannels.textInput.invokeMethod('TextInput.show');
  }

  void _onPinChanged() {
    if (!mounted) return;
    // A stale "Wrong Password" must not sit there while the user is
    // already typing a fresh try.
    if (_error != null) _error = null;
    setState(() {});
    _scheduleAutoSubmit();
  }

  /// Auto-verify: no Enter / Unlock button needed. The PIN has no
  /// fixed length, so "complete" means: at least 4 digits typed and
  /// no new digit for 1.2s. (Slow typing can submit a partial PIN
  /// early — the field stays editable and the user just keeps
  /// typing; the next pause re-submits the full PIN. The Unlock
  /// button is gone; see _submit.)
  void _scheduleAutoSubmit() {
    _autoTimer?.cancel();
    if (_lockoutLeft > 0 || _busy) return;
    final passLen = _passCtrl.text.length;
    if (widget.mode == AppLockMode.setup) {
      final confirmLen = _confirmCtrl.text.length;
      if (confirmLen >= 4) {
        _autoTimer = Timer(const Duration(milliseconds: 1200), () {
          if (mounted) _submit();
        });
      } else if (passLen >= 4 && confirmLen == 0) {
        // First PIN looks done — move on to the confirm field.
        _autoTimer = Timer(const Duration(milliseconds: 1200), () {
          if (mounted) _showKeyboard(_confirmFocus);
        });
      }
      return;
    }
    if (passLen >= 4) {
      _autoTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) _submit();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _autoTimer?.cancel();
    _passCtrl.removeListener(_onPinChanged);
    _confirmCtrl.removeListener(_onPinChanged);
    _passFocus.removeListener(_onPinChanged);
    _confirmFocus.removeListener(_onPinChanged);
    _passCtrl.dispose();
    _confirmCtrl.dispose();
    _passFocus.dispose();
    _confirmFocus.dispose();
    super.dispose();
  }

  void _refreshLockout() {
    final left = AppLockService.instance.lockoutSecondsLeft;
    if (left != _lockoutLeft && mounted) setState(() => _lockoutLeft = left);
    if (left > 0) {
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 1), _refreshLockout);
    }
  }

  String get _title {
    if (widget.title != null) return widget.title!;
    switch (widget.mode) {
      case AppLockMode.unlock:
        return 'Enter app-lock password';
      case AppLockMode.setup:
        return 'Set app-lock password';
      case AppLockMode.verify:
        return 'Enter current password';
    }
  }

  Future<void> _submit() async {
    if (_lockoutLeft > 0) return;
    _autoTimer?.cancel();
    final pass = _passCtrl.text;
    // Digits only (the fields also filter input + show a numeric
    // keyboard, but validate here too — never trust the keyboard).
    if (pass.length < 4 || !RegExp(r'^[0-9]+$').hasMatch(pass)) {
      setState(() => _error = 'PIN must be at least 4 digits (numbers only).');
      _showKeyboard(_passFocus);
      return;
    }
    if (widget.mode == AppLockMode.setup && pass != _confirmCtrl.text) {
      setState(() => _error = 'Passwords do not match.');
      _showKeyboard(_confirmFocus);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.mode == AppLockMode.setup) {
        final ok = await AppLockService.instance.setPassword(pass);
        if (!mounted) return;
        if (ok) {
          widget.onSuccess();
        } else {
          setState(
            () => _error = 'PIN must be at least 4 digits (numbers only).',
          );
        }
        return;
      }
      final ok = await AppLockService.instance.verify(pass);
      if (!mounted) return;
      if (ok) {
        widget.onSuccess();
      } else {
        _refreshLockout();
        final left = AppLockService.instance.lockoutSecondsLeft;
        setState(
          () => _error = left > 0
              ? 'Too many wrong tries. Try again in $left seconds.'
              : 'Wrong Password — ${AppLockService.instance.failsLeft} tries left.',
        );
        // Keep the keyboard up so he can retry typing at once.
        _showKeyboard(_passFocus);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Digits actually shown in the boxes: at least 4 boxes, growing
  /// with the input, at most 8 (longer PINs show their last 8 digits).
  String _shownDigits(TextEditingController controller) {
    final text = controller.text;
    if (text.length <= 8) return text;
    return text.substring(text.length - 8);
  }

  /// iPhone-style PIN digit boxes. The real input lives in an invisible
  /// 1px field below; tapping the boxes focuses it and opens the
  /// numeric keyboard. Filled boxes show a dot (or the digit when
  /// the PIN is visible); the active row gets a thin primary ring.
  Widget _pinBoxes({
    required ColorScheme scheme,
    required TextEditingController controller,
    required FocusNode focusNode,
    required String label,
    required bool autofocus,
    required bool isConfirm,
  }) {
    final lockedOut = _lockoutLeft > 0;
    final shown = _shownDigits(controller);
    final count = math.max(4, shown.length);
    final hasError = _error != null;
    final isActive = focusNode.hasFocus && !lockedOut;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
            color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
          ),
        ),
        const SizedBox(height: 10),
        LayoutBuilder(
          builder: (context, constraints) {
            const gap = 10.0;
            final boxW = ((constraints.maxWidth - gap * (count - 1)) / count)
                .clamp(30.0, 52.0);
            final boxH = boxW * 1.16;
            return GestureDetector(
              onTap: () => _showKeyboard(focusNode),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < count; i++) ...[
                    if (i > 0) const SizedBox(width: gap),
                    Container(
                      width: boxW,
                      height: boxH,
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: hasError
                              ? scheme.error.withValues(alpha: 0.55)
                              : isActive
                              ? scheme.primary.withValues(alpha: 0.4)
                              : Colors.transparent,
                          width: 1.5,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: i < shown.length
                          ? Text(
                              _obscure ? '•' : shown[i],
                              style: TextStyle(
                                fontSize: _obscure ? 22 : 17,
                                fontWeight: FontWeight.w600,
                                color: scheme.onSurface,
                              ),
                            )
                          : null,
                    ),
                  ],
                ],
              ),
            );
          },
        ),
        // Invisible input field — captures the keyboard only.
        SizedBox(
          height: 1,
          child: Opacity(
            opacity: 0,
            child: TextField(
              controller: controller,
              focusNode: focusNode,
              autofocus: autofocus,
              readOnly: lockedOut,
              showCursor: false,
              cursorColor: Colors.transparent,
              enableInteractiveSelection: false,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.number,
              textInputAction: widget.mode == AppLockMode.setup && !isConfirm
                  ? TextInputAction.next
                  : TextInputAction.done,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onSubmitted: (_) {
                if (widget.mode == AppLockMode.setup && !isConfirm) {
                  _showKeyboard(_confirmFocus);
                } else {
                  _submit();
                }
              },
              style: const TextStyle(color: Colors.transparent, fontSize: 1),
              decoration: const InputDecoration(
                border: InputBorder.none,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final lockedOut = _lockoutLeft > 0;
    final isDark = scheme.brightness == Brightness.dark;
    // Off-black aurora: deep charcoal in dark (never pure black),
    // soft mist in light — with two faint primary glows.
    final gradientColors = isDark
        ? const [Color(0xFF141416), Color(0xFF1B1B1B)]
        : [scheme.surfaceContainerLow, scheme.surface];
    final iconSize = Responsive.wPct(context, 0.20).clamp(72.0, 88.0);
    return Scaffold(
      backgroundColor: scheme.surface,
      body: Stack(
        children: [
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: gradientColors,
                ),
              ),
            ),
          ),
          Positioned(
            top: -70,
            right: -80,
            child: Container(
              width: 280,
              height: 280,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    scheme.primary.withValues(alpha: 0.14),
                    scheme.primary.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -110,
            left: -90,
            child: Container(
              width: 320,
              height: 320,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    scheme.primary.withValues(alpha: 0.10),
                    scheme.primary.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight),
                  child: IntrinsicHeight(
                    child: ResponsiveCenter(
                      maxWidth: 560,
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(begin: 0, end: 1),
                        duration: const Duration(milliseconds: 380),
                        curve: Curves.easeOutCubic,
                        builder: (context, value, child) => Opacity(
                          opacity: value,
                          child: Transform.translate(
                            offset: Offset(0, 12 * (1 - value)),
                            child: child,
                          ),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              'burak',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 6,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.5,
                                ),
                              ),
                              textAlign: TextAlign.center,
                            ),
                            SizedBox(height: Responsive.hPct(context, 0.035)),
                            Center(
                              child: Container(
                                width: iconSize,
                                height: iconSize,
                                decoration: BoxDecoration(
                                  color: scheme.primary.withValues(alpha: 0.10),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: scheme.primary.withValues(
                                      alpha: 0.20,
                                    ),
                                    width: 1,
                                  ),
                                ),
                                child: Icon(
                                  Icons.lock_rounded,
                                  size: 30,
                                  color: scheme.primary.withValues(alpha: 0.75),
                                ),
                              ),
                            ),
                            SizedBox(height: Responsive.hPct(context, 0.03)),
                            Text(
                              _title,
                              style: TextStyle(
                                fontSize: 26,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.5,
                                color: scheme.onSurface,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              widget.mode == AppLockMode.setup
                                  ? 'Numbers only — at least 4 digits. This PIN only locks this app. It is not your login password and not your phone lock.'
                                  : 'Enter your numeric app-lock PIN.',
                              style: TextStyle(
                                fontSize: 14,
                                height: 1.5,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.85,
                                ),
                              ),
                              textAlign: TextAlign.center,
                            ),
                            SizedBox(height: Responsive.hPct(context, 0.04)),
                            _pinBoxes(
                              scheme: scheme,
                              controller: _passCtrl,
                              focusNode: _passFocus,
                              label: widget.mode == AppLockMode.setup
                                  ? 'NEW PIN'
                                  : 'PIN',
                              autofocus: true,
                              isConfirm: false,
                            ),
                            if (widget.mode == AppLockMode.setup) ...[
                              const SizedBox(height: 18),
                              _pinBoxes(
                                scheme: scheme,
                                controller: _confirmCtrl,
                                focusNode: _confirmFocus,
                                label: 'CONFIRM PIN',
                                autofocus: false,
                                isConfirm: true,
                              ),
                            ],
                            const SizedBox(height: 14),
                            Center(
                              child: TextButton.icon(
                                onPressed: () =>
                                    setState(() => _obscure = !_obscure),
                                icon: Icon(
                                  _obscure
                                      ? Icons.visibility_outlined
                                      : Icons.visibility_off_outlined,
                                  size: 16,
                                  color: scheme.onSurfaceVariant.withValues(
                                    alpha: 0.6,
                                  ),
                                ),
                                label: Text(
                                  _obscure ? 'Show PIN' : 'Hide PIN',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                    color: scheme.onSurfaceVariant.withValues(
                                      alpha: 0.7,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (_error != null) ...[
                              const SizedBox(height: 4),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.error_outline_rounded,
                                    size: 15,
                                    color: scheme.error,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      _error!,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: scheme.error,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            if (lockedOut) ...[
                              const SizedBox(height: 4),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.timer_outlined,
                                    size: 15,
                                    color: scheme.error,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    'Locked for $_lockoutLeft seconds.',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: scheme.error,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            SizedBox(height: Responsive.hPct(context, 0.03)),
                            // No Unlock button: the PIN auto-verifies once
                            // it is complete (see _scheduleAutoSubmit).
                            if (_busy)
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.5,
                                      color: scheme.primary,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    'Verifying…',
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              )
                            else
                              Text(
                                widget.mode == AppLockMode.setup
                                    ? 'Type your PIN, then confirm it — each step continues on its own.'
                                    : 'Unlocks automatically when your PIN is complete.',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: scheme.onSurfaceVariant.withValues(
                                    alpha: 0.7,
                                  ),
                                ),
                                textAlign: TextAlign.center,
                              ),
                            if (widget.mode != AppLockMode.unlock) ...[
                              const SizedBox(height: 8),
                              TextButton(
                                onPressed: () => Navigator.pop(context),
                                child: Text(
                                  'Cancel',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w500,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                            SizedBox(height: Responsive.hPct(context, 0.035)),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.shield_outlined,
                                  size: 12,
                                  color: scheme.onSurfaceVariant.withValues(
                                    alpha: 0.5,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  'Secured on this device',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: scheme.onSurfaceVariant.withValues(
                                      alpha: 0.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
