// Location: lib/screens/black_hole_screen.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/black_hole_service.dart';
import '../widgets/responsive.dart';

/// Black Hole (v1.7.10) — the secret vault for hidden chats.
///
/// Entry is ONLY a double-tap on the eye in the Home header.
/// The vault asks for its PIN EVERY time it opens — there is no
/// "unlocked this session" memory: leaving the page and
/// double-tapping again asks again.
///
/// The PIN is 4 digits, set on first entry, and is COMPLETELY
/// separate from the app lock (different service, different
/// store — see [BlackHoleService]). Its settings live ONLY on
/// this page (Change PIN, behind the settings icon) — nowhere
/// else in the app.
///
/// The hidden chats themselves are the same `hidden_chats_v1`
/// set Home already kept — only the UI names changed ("Add to
/// Black Hole" instead of "Hide chat"), so chats hidden before
/// this version are already inside the vault.
class BlackHoleScreen extends StatefulWidget {
  const BlackHoleScreen({
    super.key,
    required this.hiddenChats,
    required this.onOpenChat,
    required this.onRemove,
  });

  /// Hidden chats at entry time (Home's `_hiddenIds`).
  final List<ChatItem> hiddenChats;

  /// Open a chat (Home's `_openChat` — pushes ChatScreen).
  final Future<void> Function(ChatItem) onOpenChat;

  /// Take a chat OUT of the vault (Home's `_toggleHidden`).
  final Future<void> Function(ChatItem) onRemove;

  @override
  State<BlackHoleScreen> createState() => _BlackHoleScreenState();
}

class _BlackHoleScreenState extends State<BlackHoleScreen> {
  final _service = BlackHoleService.instance;
  final _pinCtrl = TextEditingController();
  final _pinFocus = FocusNode();

  bool _pinSet = false;
  bool _loaded = false;
  bool _unlocked = false;
  bool _busy = false;
  String? _error;

  /// Setup only: 0 = enter new PIN, 1 = confirm it.
  int _setupStep = 0;
  String _newPin = '';

  /// Local copy of the vault list — unhide removes a row here
  /// at once (Home persists it through [widget.onRemove]).
  late List<ChatItem> _chats;

  int _lockoutLeft = 0;
  Timer? _lockoutTimer;

  @override
  void initState() {
    super.initState();
    _chats = List<ChatItem>.of(widget.hiddenChats);
    _pinCtrl.addListener(_onPinChanged);
    _load();
  }

  Future<void> _load() async {
    await _service.ensureLoaded();
    if (!mounted) return;
    setState(() {
      _pinSet = _service.isPinSet;
      _loaded = true;
      _lockoutLeft = _service.lockoutLeftSeconds;
    });
    if (_lockoutLeft > 0) _startLockoutTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(milliseconds: 400), () {
        if (mounted) _pinFocus.requestFocus();
      });
    });
  }

  @override
  void dispose() {
    _lockoutTimer?.cancel();
    _pinCtrl.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  void _startLockoutTimer() {
    _lockoutTimer?.cancel();
    _lockoutTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final left = _service.lockoutLeftSeconds;
      setState(() => _lockoutLeft = left);
      if (left <= 0) _lockoutTimer?.cancel();
    });
  }

  void _onPinChanged() {
    if (_error != null) setState(() => _error = null);
    if (_pinCtrl.text.length == 4 && !_busy) {
      _submitPin();
    }
  }

  Future<void> _submitPin() async {
    final pin = _pinCtrl.text;
    if (pin.length != 4) return;
    setState(() => _busy = true);
    if (!_pinSet) {
      // Setup: first entry stores the PIN, second confirms it.
      if (_setupStep == 0) {
        _newPin = pin;
        _pinCtrl.clear();
        setState(() {
          _setupStep = 1;
          _busy = false;
        });
        return;
      }
      if (pin != _newPin) {
        _pinCtrl.clear();
        setState(() {
          _setupStep = 0;
          _newPin = '';
          _error = 'PINs do not match — try again.';
          _busy = false;
        });
        return;
      }
      final ok = await _service.setPin(pin);
      if (!mounted) return;
      if (ok) {
        setState(() {
          _pinSet = true;
          _unlocked = true;
          _busy = false;
        });
      } else {
        _pinCtrl.clear();
        setState(() {
          _error = 'PIN must be exactly 4 digits.';
          _busy = false;
        });
      }
      return;
    }
    // Unlock: verify against the stored hash.
    final ok = await _service.verify(pin);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _unlocked = true;
        _busy = false;
      });
    } else {
      _pinCtrl.clear();
      final left = _service.lockoutLeftSeconds;
      setState(() {
        _lockoutLeft = left;
        _error = left > 0
            ? 'Too many wrong PINs — try again in $left s.'
            : 'Wrong PIN — try again.';
        _busy = false;
      });
      if (left > 0) _startLockoutTimer();
    }
  }

  Future<void> _removeChat(ChatItem chat) async {
    await widget.onRemove(chat);
    if (!mounted) return;
    setState(() => _chats.removeWhere((c) => c.id == chat.id));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Removed from Black Hole.')));
  }

  void _showChangePin() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _ChangePinSheet(
        onDone: () {
          Navigator.pop(ctx);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Black Hole PIN changed.')),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // The vault is always dark — black page, white text — in
    // both themes. That is the point of the name.
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: _unlocked
          ? AppBar(
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              title: const Text('Black Hole'),
              actions: [
                IconButton(
                  icon: const Icon(Icons.settings_rounded),
                  tooltip: 'Black Hole settings',
                  onPressed: _showChangePin,
                ),
              ],
            )
          : null,
      body: !_loaded
          ? const Center(
              child: CircularProgressIndicator(color: Colors.white70),
            )
          : _unlocked
          ? _vaultList()
          : _pinGate(),
    );
  }

  /// The PIN gate: setup on first entry, unlock after that.
  /// Every entry shows this — no remembered unlock.
  Widget _pinGate() {
    final title = !_pinSet
        ? (_setupStep == 0 ? 'Set a Black Hole PIN' : 'Confirm your PIN')
        : 'Black Hole';
    final subtitle = !_pinSet
        ? 'Only a 4-digit PIN — separate from App lock.'
        : 'Enter your Black Hole PIN.';
    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.wPct(context, 0.10),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 84,
                height: 84,
                decoration: const BoxDecoration(
                  color: Color(0xFF1F1F1F),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.visibility_off_rounded,
                  size: 40,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 24),
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                style: const TextStyle(color: Colors.white54, fontSize: 14),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 28),
              SizedBox(
                width: 200,
                child: TextField(
                  controller: _pinCtrl,
                  focusNode: _pinFocus,
                  enabled: _lockoutLeft <= 0 && !_busy,
                  obscureText: true,
                  obscuringCharacter: '•',
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  maxLength: 4,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 16,
                  ),
                  decoration: const InputDecoration(
                    counterText: '',
                    hintText: '••••',
                    hintStyle: TextStyle(color: Colors.white24),
                    enabledBorder: UnderlineInputBorder(
                      borderSide: BorderSide(color: Colors.white24),
                    ),
                    focusedBorder: UnderlineInputBorder(
                      borderSide: BorderSide(color: Colors.white),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (_lockoutLeft > 0)
                Text(
                  'Locked — try again in $_lockoutLeft s.',
                  style: const TextStyle(color: Colors.redAccent),
                )
              else if (_error != null)
                Text(
                  _error!,
                  style: const TextStyle(color: Colors.redAccent),
                  textAlign: TextAlign.center,
                )
              else if (!_pinSet)
                const Text(
                  'You will need this PIN every time you open Black Hole.',
                  style: TextStyle(color: Colors.white38, fontSize: 12),
                  textAlign: TextAlign.center,
                ),
              if (_busy) ...[
                const SizedBox(height: 16),
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white70,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// The vault list: hidden chats, tap to open, trailing button
  /// to take one back out.
  Widget _vaultList() {
    if (_chats.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Nothing in Black Hole yet.\nLong-press a chat, then Add to Black Hole.',
            style: TextStyle(color: Colors.white54, fontSize: 15),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _chats.length,
      separatorBuilder: (_, _) =>
          const Divider(height: 1, color: Color(0xFF2A2A2A), indent: 72),
      itemBuilder: (context, i) {
        final chat = _chats[i];
        final initial = chat.name.isNotEmpty ? chat.name[0].toUpperCase() : '?';
        return ListTile(
          leading: CircleAvatar(
            backgroundColor: chat.avatarColor,
            child: Text(
              initial,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          title: Text(
            chat.name,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
            ),
          ),
          subtitle: Text(
            chat.lastMessage.isEmpty ? '@${chat.username}' : chat.lastMessage,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54),
          ),
          trailing: IconButton(
            icon: const Icon(
              Icons.remove_circle_outline_rounded,
              color: Colors.white54,
            ),
            tooltip: 'Remove from Black Hole',
            onPressed: () => _removeChat(chat),
          ),
          onTap: () => widget.onOpenChat(chat),
        );
      },
    );
  }
}

/// Change PIN — the ONLY Black Hole setting, and it lives only
/// here, inside the vault. Verifies the current PIN first.
class _ChangePinSheet extends StatefulWidget {
  const _ChangePinSheet({required this.onDone});
  final VoidCallback onDone;

  @override
  State<_ChangePinSheet> createState() => _ChangePinSheetState();
}

class _ChangePinSheetState extends State<_ChangePinSheet> {
  final _currentCtrl = TextEditingController();
  final _newCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _currentCtrl.dispose();
    _newCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final current = _currentCtrl.text;
    final next = _newCtrl.text;
    final confirm = _confirmCtrl.text;
    if (current.length != 4 || next.length != 4 || confirm.length != 4) {
      setState(() => _error = 'Every PIN must be exactly 4 digits.');
      return;
    }
    if (next != confirm) {
      setState(() => _error = 'New PINs do not match.');
      return;
    }
    setState(() {
      _error = null;
      _busy = true;
    });
    final ok = await BlackHoleService.instance.changePin(current, next);
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) {
      widget.onDone();
    } else {
      setState(() => _error = 'Current PIN is wrong — try again.');
    }
  }

  Widget _pinField(TextEditingController ctrl, String label) {
    return TextField(
      controller: ctrl,
      obscureText: true,
      obscuringCharacter: '•',
      keyboardType: TextInputType.number,
      maxLength: 4,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(labelText: label, counterText: ''),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 20,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Change Black Hole PIN',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'Separate from App lock — this PIN only opens Black Hole.',
            style: TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 16),
          _pinField(_currentCtrl, 'Current PIN'),
          const SizedBox(height: 8),
          _pinField(_newCtrl, 'New PIN'),
          const SizedBox(height: 8),
          _pinField(_confirmCtrl, 'Confirm new PIN'),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Change PIN'),
          ),
        ],
      ),
    );
  }
}
