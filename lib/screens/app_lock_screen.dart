import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/app_lock_service.dart';
import '../theme/app_theme.dart';
import '../widgets/responsive.dart';

/// A PIN store a lock screen can talk to (v1.8.1). The app lock
/// uses [AppLockService]; Black Hole uses its own service — same
/// screen design, different store. The screen never knows which
/// one it is talking to.
abstract class PinLockBackend {
  Future<bool> verify(String pin);
  Future<bool> setPin(String pin);
  int get pinLength;
  int get lockoutSecondsLeft;
  int get failsLeft;
}

/// The app-lock backend: the [AppLockScreen] default when no
/// [AppLockScreen.backend] is given, so every existing caller
/// behaves exactly as before.
class _AppLockBackend implements PinLockBackend {
  @override
  Future<bool> verify(String pin) => AppLockService.instance.verify(pin);

  @override
  Future<bool> setPin(String pin) => AppLockService.instance.setPassword(pin);

  @override
  int get pinLength => AppLockService.instance.pinLength;

  @override
  int get lockoutSecondsLeft => AppLockService.instance.lockoutSecondsLeft;

  @override
  int get failsLeft => AppLockService.instance.failsLeft;
}

/// App-lock screens — password ONLY. No fingerprint, no phone lock,
/// no "use login password" option. The login password never opens
/// this screen; only the custom app-lock password does.
///
/// Design: iPhone / Cloud-AI style — aurora gradient on off-black
/// (never pure black), glass lock medallion, iPhone-style PIN digit
/// boxes with a hidden input field, gradient button with a soft glow.
/// The PIN is EXACTLY 4 digits (v1.1.18): four boxes, no more.
/// Legacy safety: a PIN set before this version with MORE than 4
/// digits still unlocks with its old length (its box count matches
/// the stored length) until it is changed — a new PIN is always 4.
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
    this.maxAttempts,
    this.onTooManyAttempts,
    this.backend,
    this.medallion,
    this.setupSubtitle,
    this.unlockSubtitle,
    this.onCancel,
    this.onForgotPin,
  });
  final AppLockMode mode;
  final VoidCallback onSuccess;
  final String? title;

  /// Which PIN store to talk to (v1.8.1). Null = the app lock —
  /// every existing caller passes nothing and is untouched.
  /// Black Hole passes its own backend.
  final PinLockBackend? backend;

  /// The medallion icon (v1.8.1). Null = the lock. Black Hole
  /// passes its tall (rotated) eye here.
  final Widget? medallion;

  /// Subtitle overrides (v1.8.1). Null = the app-lock texts.
  final String? setupSubtitle;
  final String? unlockSubtitle;

  /// Back out without unlocking (v1.8.1). When given, a Cancel
  /// button shows even in unlock mode and calls this instead of
  /// popping the route — Black Hole uses it to close its overlay.
  /// Null = the old behaviour (Cancel only in setup/verify, and
  /// it pops; unlock mode has no Cancel at all).
  final VoidCallback? onCancel;

  /// "Forgot PIN?" action (v1.8.7). When given AND the mode is
  /// unlock, a quiet text button shows under Cancel. Black Hole
  /// passes it (recovery-words reset); the app lock passes
  /// nothing, so its screen is exactly as before.
  final VoidCallback? onForgotPin;

  /// Attempt cap (v1.4.5, Hidden filter gate): after this many
  /// wrong PINs in this screen, [onTooManyAttempts] runs instead
  /// of showing another error — the caller closes the app.
  /// Null = the normal app-lock behaviour (5 wrong -> 30s lockout).
  final int? maxAttempts;
  final VoidCallback? onTooManyAttempts;

  @override
  State<AppLockScreen> createState() => _AppLockScreenState();
}

class _AppLockScreenState extends State<AppLockScreen> {
  static final _appLockBackend = _AppLockBackend();

  /// The PIN store this screen talks to (v1.8.1): the caller's
  /// backend, or the app lock when none was given.
  PinLockBackend get _backend => widget.backend ?? _appLockBackend;

  final _passCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  final _passFocus = FocusNode();
  final _confirmFocus = FocusNode();
  bool _obscure = true;
  bool _busy = false;
  // One success only (v1.4.6): the PIN auto-submits on the last
  // digit AND the keyboard Go button also submits — a second
  // submit after a correct PIN called onSuccess twice, which
  // popped the lock route AND the route under it (Home), leaving
  // an empty navigator = black screen. Guarded here, so no caller
  // can ever double-fire a success (it also stops a wrong PIN
  // from being counted twice towards the attempt cap).
  bool _successFired = false;
  String? _error;
  int _lockoutLeft = 0;
  // Wrong PINs in THIS screen (v1.4.5, attempt cap).
  int _wrongTries = 0;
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

  /// Auto-verify: no Done press, no button. The PIN length is known
  /// (stored by AppLockService when the PIN was set), so the moment
  /// the typed length equals it, the PIN is complete and is checked
  /// at once. The 1.2s pause is only a fallback for old PINs whose
  /// length was never stored — and with a known length a slow typer
  /// can never submit a partial PIN early. Setup: the confirm field
  /// submits the moment its length equals the first PIN's length;
  /// the pause is only used to move from the first field to confirm.
  void _scheduleAutoSubmit() {
    _autoTimer?.cancel();
    // Never schedule after a success (v1.4.9): the focus-loss
    // listener fires when the route pops, and without this guard
    // it re-submitted the already-accepted PIN.
    if (_lockoutLeft > 0 || _busy || _successFired) return;
    final passLen = _passCtrl.text.length;
    if (widget.mode == AppLockMode.setup) {
      final confirmLen = _confirmCtrl.text.length;
      if (confirmLen >= 4 && confirmLen == passLen) {
        // Confirmation complete — check it at once.
        _submit();
      } else if (confirmLen == 0 && passLen >= 4) {
        // First PIN looks done — move on to the confirm field.
        _autoTimer = Timer(const Duration(milliseconds: 1200), () {
          if (mounted) _showKeyboard(_confirmFocus);
        });
      }
      return;
    }
    final knownLen = _backend.pinLength;
    if (knownLen >= 4) {
      if (passLen == knownLen) {
        // Last digit typed — check it at once, no pause, no Done.
        _submit();
      }
      return;
    }
    // Fallback for PINs set before the length was stored: "complete"
    // means at least 4 digits typed and no new digit for 1.2s.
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
    final left = _backend.lockoutSecondsLeft;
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

  /// How many digits the PIN may have here. Setup: exactly 4.
  /// Unlock/verify: the stored length when known (4, or a legacy
  /// longer PIN — it must still unlock), 8 when the length was
  /// never stored (old PINs were 4-8 digits; the 1.2s-pause
  /// fallback still decides "complete" there).
  int get _maxPinLen {
    if (widget.mode == AppLockMode.setup) return 4;
    final known = _backend.pinLength;
    if (known > 0) return known;
    return 8;
  }

  /// How many boxes to draw. Known length (or setup): exactly that
  /// many. Unknown legacy length: the old growing row (4 to 8).
  int _boxCount(String shown) {
    if (widget.mode == AppLockMode.setup) return 4;
    final known = _backend.pinLength;
    if (known > 0) return known;
    return math.max(4, shown.length).clamp(4, 8);
  }

  Future<void> _submit() async {
    if (_lockoutLeft > 0 || _busy || _successFired) return;
    _autoTimer?.cancel();
    final pass = _passCtrl.text;
    // Digits only (the fields also filter input + show a numeric
    // keyboard, but validate here too — never trust the keyboard).
    // Setup takes EXACTLY 4 digits; unlock takes the stored length
    // (a legacy longer PIN still has to pass here).
    if (widget.mode == AppLockMode.setup) {
      if (pass.length != 4 || !RegExp(r'^[0-9]+$').hasMatch(pass)) {
        setState(() => _error = 'PIN must be exactly 4 digits (numbers only).');
        _showKeyboard(_passFocus);
        return;
      }
    } else if (pass.length < 4 || !RegExp(r'^[0-9]+$').hasMatch(pass)) {
      setState(() => _error = 'PIN must be at least 4 digits (numbers only).');
      _showKeyboard(_passFocus);
      return;
    }
    if (widget.mode == AppLockMode.setup && pass != _confirmCtrl.text) {
      // Clear the confirmation first (its listener clears a stale
      // error), then show the error — he can retype it at once.
      _confirmCtrl.clear();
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
        final ok = await _backend.setPin(pass);
        if (!mounted) return;
        if (ok) {
          // One success only (v1.4.9): the setup branch NEVER set
          // _successFired, so a late re-submit (keyboard Go, or the
          // focus-loss listener firing when the route pops) called
          // onSuccess a second time and popped the route UNDER the
          // setup screen (Settings, then Home) — empty navigator =
          // black screen. Set it here, exactly like unlock does.
          _successFired = true;
          widget.onSuccess();
        } else {
          setState(
            () => _error = 'PIN must be exactly 4 digits (numbers only).',
          );
        }
        return;
      }
      final ok = await _backend.verify(pass);
      if (!mounted) return;
      if (ok) {
        _successFired = true;
        widget.onSuccess();
      } else {
        // Wrong PIN: clear the field FIRST (its listener clears a
        // stale error, so the error must be set after the clear),
        // then show the error — he can retype at once.
        _passCtrl.clear();
        _refreshLockout();
        // Attempt cap (v1.4.5, Hidden filter gate): too many
        // wrong tries ends the screen at once — the caller closes
        // the app instead of showing another error.
        if (widget.maxAttempts != null) {
          _wrongTries += 1;
          if (_wrongTries >= widget.maxAttempts!) {
            widget.onTooManyAttempts?.call();
            return;
          }
        }
        final left = _backend.lockoutSecondsLeft;
        final triesLeft = widget.maxAttempts != null
            ? widget.maxAttempts! - _wrongTries
            : _backend.failsLeft;
        setState(
          () => _error = left > 0
              ? 'Too many wrong tries. Try again in $left seconds.'
              : 'Wrong Password — $triesLeft tries left.',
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
    final count = _boxCount(shown);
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
                      // Filled box: a BIG bullet (v1.1.18, was 22)
                      // that pops in with a scale animation each
                      // time a digit lands.
                      child: i < shown.length
                          ? AnimatedSwitcher(
                              duration: const Duration(milliseconds: 180),
                              transitionBuilder: (child, animation) =>
                                  ScaleTransition(
                                    scale: Tween<double>(begin: 0.4, end: 1.0)
                                        .animate(
                                          CurvedAnimation(
                                            parent: animation,
                                            curve: Curves.easeOutBack,
                                          ),
                                        ),
                                    child: child,
                                  ),
                              child: Text(
                                _obscure ? '•' : shown[i],
                                key: ValueKey('filled$i'),
                                style: TextStyle(
                                  fontSize: _obscure ? 30 : 17,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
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
              // 'Go', not 'Done': the PIN is checked the moment it
              // is complete, so no keyboard press is ever needed.
              // onSubmitted stays as a harmless fallback.
              textInputAction: widget.mode == AppLockMode.setup && !isConfirm
                  ? TextInputAction.next
                  : TextInputAction.go,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                // Exactly 4 digits on setup; the stored (or legacy)
                // length on unlock — typing past it is impossible.
                LengthLimitingTextInputFormatter(_maxPinLen),
              ],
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
        ? const [AppColors.gradientCharcoal, AppColors.pageDark]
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
                              'tabut',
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
                                child:
                                    widget.medallion ??
                                    Icon(
                                      Icons.lock_rounded,
                                      size: 30,
                                      color: scheme.primary.withValues(
                                        alpha: 0.75,
                                      ),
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
                                  ? widget.setupSubtitle ??
                                        'Numbers only — exactly 4 digits. This PIN only locks this app. It is not your login password and not your phone lock.'
                                  : widget.unlockSubtitle ??
                                        'Enter your numeric app-lock PIN.',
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
                            // No Unlock button, no Done press: the PIN is
                            // checked the moment it is complete
                            // (see _scheduleAutoSubmit).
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
                                    ? 'Type your PIN, then confirm it — it saves as soon as the confirmation matches.'
                                    : 'Unlocks as soon as your PIN is complete — no Done needed.',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: scheme.onSurfaceVariant.withValues(
                                    alpha: 0.7,
                                  ),
                                ),
                                textAlign: TextAlign.center,
                              ),
                            if (widget.mode != AppLockMode.unlock ||
                                widget.onCancel != null) ...[
                              const SizedBox(height: 8),
                              TextButton(
                                onPressed:
                                    widget.onCancel ??
                                    () => Navigator.pop(context),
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
                            // Forgot PIN (v1.8.7): unlock mode
                            // only, and only when the caller
                            // provides the action (Black Hole).
                            // A quiet text button, not a pill —
                            // the pill-button rules keep text
                            // links as links.
                            if (widget.mode == AppLockMode.unlock &&
                                widget.onForgotPin != null) ...[
                              const SizedBox(height: 4),
                              TextButton(
                                onPressed: widget.onForgotPin,
                                child: Text(
                                  'Forgot PIN?',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.primary,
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
