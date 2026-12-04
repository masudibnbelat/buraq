// Location: lib/screens/delete_account_sheet.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/recovery_words.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Show the delete-account sheet (Settings → Account).
///
/// [wordsSet] is the Settings "Set" / "Not set" flag — null when
/// the status call never answered (offline): then the words field
/// shows and the server decides on submit. [onSetWords] opens the
/// recovery-words sheet; the sheet pops itself first, then calls
/// it. [onDeleted] runs after the sheet pops itself, once the
/// server confirmed the delete: the caller wipes local data and
/// signs out to the welcome screen.
///
/// Verification is the 1-3 secret words ONLY — no phone screen
/// lock, no password (the user's call). The words are never
/// logged or persisted; the fields clear when the sheet closes.
Future<void> showDeleteAccountSheet({
  required BuildContext context,
  required bool? wordsSet,
  required VoidCallback onSetWords,
  required Future<void> Function() onDeleted,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => _DeleteAccountSheet(
      wordsSet: wordsSet,
      onSetWords: onSetWords,
      onDeleted: onDeleted,
    ),
  );
}

class _DeleteAccountSheet extends StatefulWidget {
  const _DeleteAccountSheet({
    required this.wordsSet,
    required this.onSetWords,
    required this.onDeleted,
  });
  final bool? wordsSet;
  final VoidCallback onSetWords;
  final Future<void> Function() onDeleted;

  @override
  State<_DeleteAccountSheet> createState() => _DeleteAccountSheetState();
}

class _DeleteAccountSheetState extends State<_DeleteAccountSheet> {
  final _wordsCtrl = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _wordsCtrl.dispose();
    super.dispose();
  }

  /// Words are the only credential: validate locally, then the
  /// server verifies against the stored Argon2id hash. A failed
  /// delete (wrong words, offline, words not set) shows the
  /// server's message and changes NOTHING locally — the wipe
  /// only runs after a confirmed success, via [onDeleted].
  Future<void> _submit() async {
    final wordsErr = validateRecoveryWords(_wordsCtrl.text);
    if (wordsErr != null) {
      setState(() => _error = wordsErr);
      return;
    }
    final words = normalizeRecoveryWords(_wordsCtrl.text);
    final username = AuthService.instance.username;
    if (username == null || username.isEmpty) {
      setState(() => _error = 'Log in first.');
      return;
    }
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      await ApiClient().deleteAccount(username: username, recoveryWords: words);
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
    Navigator.pop(context);
    await widget.onDeleted();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final wordsNotSet = widget.wordsSet == false;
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
              'Delete account',
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.05), 20.0),
                fontWeight: FontWeight.w700,
                color: scheme.error,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.006)),
            Text(
              'This is permanent and cannot be undone. Your account, '
              'stories and group memberships will be deleted from the '
              'server, and this phone\u2019s chats and local data will '
              'be wiped. You will be signed out to the welcome screen.',
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                color: scheme.onSurfaceVariant,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            if (wordsNotSet) ...[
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
                      'Set your recovery words in Settings first.',
                      style: TextStyle(fontSize: 13, color: scheme.error),
                    ),
                  ),
                ],
              ),
              SizedBox(height: Responsive.hPct(context, 0.02)),
              BuraqPillButton(
                label: 'Set recovery words',
                onPressed: () {
                  Navigator.pop(context);
                  widget.onSetWords();
                },
                variant: BuraqPillVariant.primary,
                fullWidth: true,
                large: true,
              ),
            ] else ...[
              TextField(
                controller: _wordsCtrl,
                decoration: _fieldDecoration(
                  label: 'Secret words (1-3 words)',
                  icon: Icons.key_rounded,
                ),
                textCapitalization: TextCapitalization.none,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 2,
                minLines: 1,
                textInputAction: TextInputAction.done,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submit(),
              ),
              Text(
                'Enter your secret words to delete your account.',
                style: TextStyle(
                  fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                  color: scheme.onSurfaceVariant,
                ),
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
                label: 'Delete my account',
                onPressed: _busy || _wordsCtrl.text.trim().isEmpty
                    ? null
                    : _submit,
                variant: BuraqPillVariant.danger,
                fullWidth: true,
                large: true,
                busy: _busy,
              ),
            ],
            SizedBox(height: Responsive.hPct(context, 0.01)),
            Center(
              child: TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.symmetric(
                    horizontal: Responsive.wPct(context, 0.04),
                    vertical: Responsive.hPct(context, 0.014),
                  ),
                ),
                child: Text(
                  'Cancel',
                  style: TextStyle(
                    fontSize: math.min(Responsive.wPct(context, 0.042), 16.0),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Filled input decoration — the app's modern input language
/// (same as the recovery-words sheet): a filled rounded box with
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
