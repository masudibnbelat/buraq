// Location: lib/screens/recovery_words_sheet.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/recovery_words.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Show the set/change recovery-words sheet (v1.8.8, Settings).
/// [hasWords] decides the title ("Set" vs "Change"). [onSaved]
/// runs after a successful save — the caller refreshes its
/// "Set" / "Not set" subtitle there. The words are never shown
/// back anywhere: the sheet only takes them in, and the server
/// stores only their Argon2id hash.
Future<void> showRecoveryWordsSheet({
  required BuildContext context,
  required bool hasWords,
  required VoidCallback onSaved,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => _RecoveryWordsSheet(hasWords: hasWords, onSaved: onSaved),
  );
}

/// Set/change the 1-3 recovery words. Setting requires the
/// account password as confirmation (server-enforced). The
/// words live only in these controllers — never logged, never
/// persisted — and the fields clear when the sheet closes.
class _RecoveryWordsSheet extends StatefulWidget {
  const _RecoveryWordsSheet({required this.hasWords, required this.onSaved});
  final bool hasWords;
  final VoidCallback onSaved;

  @override
  State<_RecoveryWordsSheet> createState() => _RecoveryWordsSheetState();
}

class _RecoveryWordsSheetState extends State<_RecoveryWordsSheet> {
  final _wordsCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _wordsCtrl.dispose();
    _confirmCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final wordsErr = validateRecoveryWords(_wordsCtrl.text);
    if (wordsErr != null) {
      setState(() => _error = wordsErr);
      return;
    }
    final words = normalizeRecoveryWords(_wordsCtrl.text);
    if (normalizeRecoveryWords(_confirmCtrl.text) != words) {
      setState(() => _error = 'Recovery words do not match.');
      return;
    }
    final password = _passCtrl.text;
    if (password.isEmpty) {
      setState(() => _error = 'Enter your current password.');
      return;
    }
    final token = AuthService.instance.token;
    if (token == null || token.isEmpty) {
      setState(() => _error = 'Log in first.');
      return;
    }
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      await ApiClient().setRecoveryWords(token, words, password);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
      return;
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Could not reach the server. Try again.';
      });
      return;
    }
    if (!mounted) return;
    widget.onSaved();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          Responsive.wPct(context, 0.05),
          Responsive.hPct(context, 0.012),
          Responsive.wPct(context, 0.05),
          MediaQuery.of(context).viewInsets.bottom +
              Responsive.hPct(context, 0.025),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: math.min(Responsive.wPct(context, 0.11), 40.0),
                height: math.max(Responsive.hPct(context, 0.006), 4.0),
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.018)),
            Text(
              widget.hasWords ? 'Change recovery words' : 'Set recovery words',
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.05), 20.0),
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.006)),
            Text(
              'Choose 1 to 3 words you will remember. These same words reset your account password and your Black Hole PIN. We never show them back.',
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                color: scheme.onSurfaceVariant,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            TextField(
              controller: _wordsCtrl,
              decoration: _fieldDecoration(
                label: 'Recovery words (1-3 words)',
                icon: Icons.key_rounded,
              ),
              textCapitalization: TextCapitalization.none,
              autocorrect: false,
              enableSuggestions: false,
              maxLines: 2,
              minLines: 1,
              textInputAction: TextInputAction.next,
            ),
            SizedBox(height: Responsive.hPct(context, 0.012)),
            TextField(
              controller: _confirmCtrl,
              decoration: _fieldDecoration(
                label: 'Confirm recovery words',
                icon: Icons.key_rounded,
              ),
              textCapitalization: TextCapitalization.none,
              autocorrect: false,
              enableSuggestions: false,
              maxLines: 2,
              minLines: 1,
              textInputAction: TextInputAction.next,
            ),
            SizedBox(height: Responsive.hPct(context, 0.012)),
            TextField(
              controller: _passCtrl,
              obscureText: true,
              obscuringCharacter: '•',
              // Numbers only (v1.1.22): Tabut passwords are digits
              // only, so the number keyboard opens here too.
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: _fieldDecoration(
                label: 'Current password',
                icon: Icons.lock_rounded,
              ),
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
            ),
            if (_error != null) ...[
              SizedBox(height: Responsive.hPct(context, 0.012)),
              Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 16,
                    color: scheme.error,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(fontSize: 13, color: scheme.error),
                    ),
                  ),
                ],
              ),
            ],
            SizedBox(height: Responsive.hPct(context, 0.02)),
            BuraqPillButton(
              label: 'Save recovery words',
              onPressed: _busy ? null : _submit,
              variant: BuraqPillVariant.primary,
              fullWidth: true,
              large: true,
              busy: _busy,
            ),
          ],
        ),
      ),
    );
  }
}

/// Filled input decoration — the app's modern input language
/// (same as the Black Hole sheets): a filled rounded box with
/// no underline, so the field lifts off the sheet background.
InputDecoration _fieldDecoration({required String label, IconData? icon}) {
  return InputDecoration(
    labelText: label,
    prefixIcon: icon == null ? null : Icon(icon),
    filled: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(16),
      borderSide: BorderSide.none,
    ),
    counterText: '',
  );
}
