import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/recovery_words.dart';
import '../theme/app_theme.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'recovery_screen.dart';

/// ONE unified form — only Username + Password.
///
/// The server (POST /auth/user-form) decides: username exists and
/// the password matches -> logged in; username does not exist -> a
/// new account is created. A wrong password is an error — NEVER a
/// new account over an existing username.
///
/// No extra text on this page: no explanation paragraph, no rules
/// hint, no API / server text anywhere. Only the two inputs, the
/// Continue button and the recovery link.
///
/// New accounts MUST set recovery words (step 2) — 1 to 3 words,
/// mandatory, not skippable. There is no 12-word phrase any more:
/// the user asked for their own words only, and forgetting the
/// password is fixed with those same words (see RecoveryScreen).
/// The same words also prove the Black Hole "Forgot PIN".
class AuthScreen extends StatefulWidget {
  const AuthScreen({
    super.key,
    required this.themeController,
    required this.onSignedIn,
  });
  final ThemeController themeController;
  final VoidCallback onSignedIn;

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _wordsCtrl = TextEditingController();
  String? _error;
  bool _obscure = true;
  bool _busy = false;

  /// Live username check: null = not checked yet, true = already
  /// registered, false = free (a new account will be created).
  Timer? _userCheckTimer;
  bool? _userExists;
  bool _checkingUser = false;

  /// 0 = username + password, 1 = set recovery secret (new account).
  int _step = 0;

  @override
  void initState() {
    super.initState();
    // DATA-LOSS FIX (v1.1.15): after a dead token the user has to log
    // in again — prefill the username they used last on this phone,
    // so re-login is just the password. Never creates anything; the
    // server still decides login vs. new account.
    AuthService.lastUsername().then((name) {
      if (!mounted || name == null || name.isEmpty) return;
      if (_userCtrl.text.isNotEmpty) return;
      _userCtrl.text = name;
      _onUsernameChanged(name);
    });
  }

  @override
  void dispose() {
    _userCheckTimer?.cancel();
    _userCtrl.dispose();
    _passCtrl.dispose();
    _wordsCtrl.dispose();
    super.dispose();
  }

  /// Called on every keystroke in the username field: after a short
  /// pause, asks the server if the name is taken. Green + tick =
  /// free, red = already registered.
  void _onUsernameChanged(String value) {
    _userCheckTimer?.cancel();
    final username = value.trim();
    if (validateUsername(username) != null) {
      if (mounted) {
        setState(() {
          _userExists = null;
          _checkingUser = false;
        });
      }
      return;
    }
    setState(() => _checkingUser = true);
    _userCheckTimer = Timer(const Duration(milliseconds: 600), () async {
      bool exists;
      try {
        exists = await ApiClient().userExists(username);
      } catch (_) {
        if (mounted) setState(() => _checkingUser = false);
        return;
      }
      if (mounted) {
        setState(() {
          _userExists = exists;
          _checkingUser = false;
        });
      }
    });
  }

  /// Login succeeded: tell the app (home switches to the chat list)
  /// AND pop this pushed login route. Without the pop, the login
  /// page stays on top of the home page and it looks like the login
  /// "did nothing" — no error, no home. That was the bug behind
  /// "login hocce na" and "logout korle abr login hoy na".
  void _signedIn() {
    widget.onSignedIn();
    if (mounted && Navigator.canPop(context)) Navigator.pop(context);
  }

  Future<void> _submitForm() async {
    final uErr = validateUsername(_userCtrl.text);
    final pErr = validatePassword(_passCtrl.text);
    setState(() => _error = uErr ?? pErr);
    if (_error != null) return;
    setState(() => _busy = true);
    try {
      final result = await AuthService.instance.userForm(
        username: _userCtrl.text.trim(),
        password: _passCtrl.text,
      );
      if (!mounted) return;
      if (result.created) {
        // New account: the recovery words are mandatory before entry.
        setState(() => _step = 1);
      } else {
        _signedIn();
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted)
        setState(() => _error = 'Could not reach the server. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Mandatory: no skip. The words are saved, then straight into
  /// the app. The password just typed is sent along as the
  /// confirmation the server requires for setting words.
  Future<void> _saveWords() async {
    final wordsErr = validateRecoveryWords(_wordsCtrl.text);
    if (wordsErr != null) {
      setState(() => _error = wordsErr);
      return;
    }
    final words = normalizeRecoveryWords(_wordsCtrl.text);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await AuthService.instance.setRecoveryWords(words, _passCtrl.text);
      if (!mounted) return;
      _signedIn();
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted)
        setState(() => _error = 'Could not reach the server. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  InputDecoration _fieldDecoration({
    required String label,
    required IconData icon,
    Widget? suffix,
    Color? borderColor,
  }) {
    final border = borderColor == null
        ? const OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(16)),
            borderSide: BorderSide.none,
          )
        : OutlineInputBorder(
            borderRadius: const BorderRadius.all(Radius.circular(16)),
            borderSide: BorderSide(color: borderColor, width: 1.5),
          );
    return InputDecoration(
      labelText: label,
      prefixIcon: Icon(icon),
      suffixIcon: suffix,
      filled: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: border,
      enabledBorder: border,
      focusedBorder: border,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Tabut')),
      body: SingleChildScrollView(
        padding: EdgeInsets.all(Responsive.horizontalPadding(context) + 8),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: _step == 1 ? _secretStep() : _formStep(scheme),
          ),
        ),
      ),
    );
  }

  Widget _formStep(ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: Responsive.hPct(context, 0.02)),
        // New logo (v1.6.14): traced SVG of the user's black
        // 'S' mark, transparent. White variant on dark theme
        // so it never vanishes.
        Center(
          child: SvgPicture.asset(
            Theme.of(context).brightness == Brightness.dark
                ? 'assets/app_logo_white.svg'
                : 'assets/app_logo.svg',
            width: 72,
            height: 72,
          ),
        ),
        const SizedBox(height: 20),
        const Text(
          'Welcome',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 4),
        Text(
          'Log in or create your account',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 28),
        TextField(
          controller: _userCtrl,
          onChanged: _onUsernameChanged,
          decoration: _fieldDecoration(
            label: 'Username',
            icon: Icons.person_rounded,
            borderColor: _userExists == null
                ? null
                : _userExists!
                ? Colors.red
                : Colors.green,
            suffix: _checkingUser
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : _userExists == null
                ? null
                : Icon(
                    _userExists!
                        ? Icons.cancel_rounded
                        : Icons.check_circle_rounded,
                    color: _userExists! ? Colors.red : Colors.green,
                  ),
          ),
          textInputAction: TextInputAction.next,
        ),
        if (_userExists != null) ...[
          const SizedBox(height: 6),
          Text(
            _userExists! ? 'Already registered' : 'Not registered',
            style: TextStyle(
              fontSize: 12,
              color: _userExists! ? Colors.red : Colors.green,
            ),
          ),
        ],
        const SizedBox(height: 12),
        TextField(
          controller: _passCtrl,
          obscureText: _obscure,
          // Numbers only (v1.1.22): the password is digits only, so
          // the number keyboard opens instead of the full one. The
          // form is shared by login AND register, so both get it.
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: _fieldDecoration(
            label: 'Password',
            icon: Icons.lock_rounded,
            suffix: IconButton(
              icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
          ),
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _submitForm(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.error),
          ),
        ],
        const SizedBox(height: 20),
        // v1.7.0: shared pill — primary, large, full width.
        BuraqPillButton(
          label: 'Continue',
          onPressed: _busy ? null : _submitForm,
          variant: BuraqPillVariant.primary,
          fullWidth: true,
          large: true,
          busy: _busy,
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => const RecoveryScreen(isRecovery: true),
            ),
          ),
          child: const Text('Forgot password?'),
        ),
      ],
    );
  }

  /// Step 2 for a brand-new account only: 1-3 recovery words
  /// that can reset the password later. Mandatory — this is the
  /// ONLY recovery method now; the 12-word phrase is gone. The
  /// same words also prove the Black Hole "Forgot PIN".
  Widget _secretStep() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Set recovery words',
          style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 4),
        Text(
          'Choose 1 to 3 words you will remember, separated by spaces. If you forget your password — or your Black Hole PIN — these same words let you set a new one.',
          style: TextStyle(
            fontSize: 14,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 20),
        TextField(
          controller: _wordsCtrl,
          decoration: _fieldDecoration(
            label: 'Recovery words (1-3 words)',
            icon: Icons.key_rounded,
          ),
          textCapitalization: TextCapitalization.none,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _saveWords(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 20),
        // v1.7.0: shared pill — primary, large, full width.
        BuraqPillButton(
          label: 'Save & continue',
          onPressed: _busy ? null : _saveWords,
          variant: BuraqPillVariant.primary,
          fullWidth: true,
          large: true,
          busy: _busy,
        ),
      ],
    );
  }
}
