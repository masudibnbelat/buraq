import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../widgets/responsive.dart';

/// Forgot-password screen — recovery word ONLY.
///
/// There is no 12-word phrase any more (removed v1.0.2, user order).
/// How it works:
/// 1. Enter your username.
/// 2. Enter the recovery word you set when you created the account
///    (mandatory at registration since v1.0.2).
/// 3. Enter a new password.
/// The new password takes effect 24 hours after confirmation
/// (server-enforced); the old password still works until then.
class RecoveryScreen extends StatefulWidget {
  const RecoveryScreen({super.key, this.isRecovery = false});
  final bool isRecovery;

  @override
  State<RecoveryScreen> createState() => _RecoveryScreenState();
}

class _RecoveryScreenState extends State<RecoveryScreen> {
  bool _busy = false;
  bool _identified = false;
  String? _error;
  String? _status;
  String? _effectiveAt;

  final _userCtrl = TextEditingController();
  final _secretCtrl = TextEditingController();
  final _newPassCtrl = TextEditingController();

  @override
  void dispose() {
    _userCtrl.dispose();
    _secretCtrl.dispose();
    _newPassCtrl.dispose();
    super.dispose();
  }

  Future<void> _identify() async {
    final username = _userCtrl.text.trim();
    if (username.isEmpty) {
      setState(() => _error = 'Enter your username first.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      final message = await AuthService.instance.api.recoveryStart(
        username: username,
      );
      if (!mounted) return;
      setState(() {
        _identified = true;
        _status = message;
      });
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted)
        setState(() => _error = 'Could not reach the server. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmSecret() async {
    final username = _userCtrl.text.trim();
    final secret = _secretCtrl.text.trim();
    final newPass = _newPassCtrl.text;
    if (secret.length < 4) {
      setState(() => _error = 'Enter your recovery word.');
      return;
    }
    final pErr = validatePassword(newPass);
    if (pErr != null) {
      setState(() => _error = pErr);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      final data = await AuthService.instance.recoverWithSecret(
        username: username,
        secret: secret,
        newPassword: newPass,
      );
      if (!mounted) return;
      final effective = data['effective_at'];
      setState(() {
        _status =
            (data['message'] as String?) ??
            'Recovery word correct. The new password takes effect 24 hours from now.';
        _effectiveAt = effective == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(
                (effective as num).toInt() * 1000,
              ).toLocal().toString();
      });
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted)
        setState(() => _error = 'Could not reach the server. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  InputDecoration _field(String label, {IconData? icon}) {
    return InputDecoration(
      labelText: label,
      prefixIcon: icon == null ? null : Icon(icon),
      filled: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide.none,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Recover account')),
      body: SingleChildScrollView(
        padding: EdgeInsets.all(Responsive.horizontalPadding(context) + 8),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Forgot password?',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                Text(
                  'Enter your username, then your recovery word.',
                  style: TextStyle(
                    fontSize: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: _userCtrl,
                  decoration: _field('Username', icon: Icons.person_rounded),
                  textInputAction: TextInputAction.next,
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 56,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(28),
                      ),
                    ),
                    onPressed: _busy || _identified ? null : _identify,
                    child: _busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text(
                            'Continue',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                  ),
                ),
                if (_identified) ...[
                  const SizedBox(height: 20),
                  TextField(
                    controller: _secretCtrl,
                    decoration: _field(
                      'Recovery word',
                      icon: Icons.key_rounded,
                    ),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _newPassCtrl,
                    obscureText: true,
                    // Numbers only (v1.1.22): the login field takes
                    // digits only, so a password set here with
                    // letters could never be typed back in.
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: _field(
                      'New password',
                      icon: Icons.lock_rounded,
                    ),
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmSecret(),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    height: 56,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(28),
                        ),
                      ),
                      onPressed: _busy ? null : _confirmSecret,
                      child: _busy
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text(
                              'Change password',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                    ),
                  ),
                ],
                if (_status != null) ...[
                  const SizedBox(height: 12),
                  Text(_status!, style: const TextStyle(fontSize: 13)),
                  if (_effectiveAt != null)
                    Text(
                      'New password works from: $_effectiveAt',
                      style: const TextStyle(fontSize: 13),
                    ),
                  const SizedBox(height: 8),
                  const Text(
                    'Your old password still works until then.',
                    style: TextStyle(fontSize: 13),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: scheme.error),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
