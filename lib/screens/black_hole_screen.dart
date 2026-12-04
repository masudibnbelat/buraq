// Location: lib/screens/black_hole_screen.dart
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/black_hole_service.dart';
import 'app_lock_screen.dart';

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
/// DESIGN (v1.8.1): the PIN gate is the app-lock screen itself
/// ([AppLockScreen] with the Black Hole backend — same aurora
/// gradient, same digit boxes, same theme colours), only the
/// medallion is the tall (rotated) eye instead of the lock. The
/// vault list uses the app theme like every other screen — no
/// hardcoded black. And the vault opens INSIDE the Chats tab
/// (not as a pushed route), so the app's own interface — the
/// bottom navbar included — stays exactly as it is.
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
    required this.onClose,
  });

  /// Hidden chats at entry time (Home's `_hiddenIds`).
  final List<ChatItem> hiddenChats;

  /// Open a chat (Home's `_openChat` — pushes ChatScreen).
  final Future<void> Function(ChatItem) onOpenChat;

  /// Take a chat OUT of the vault (Home's `_toggleHidden`).
  final Future<void> Function(ChatItem) onRemove;

  /// Leave the vault (Home closes the overlay — the bottom
  /// navbar never went away, so this just shows the chat list).
  final VoidCallback onClose;

  @override
  State<BlackHoleScreen> createState() => _BlackHoleScreenState();
}

/// The Black Hole PIN store, as a lock-screen backend (v1.8.1).
class _BlackHoleBackend implements PinLockBackend {
  @override
  Future<bool> verify(String pin) => BlackHoleService.instance.verify(pin);

  @override
  Future<bool> setPin(String pin) => BlackHoleService.instance.setPin(pin);

  @override
  int get pinLength => BlackHoleService.instance.pinLength;

  @override
  int get lockoutSecondsLeft => BlackHoleService.instance.lockoutLeftSeconds;

  @override
  int get failsLeft => BlackHoleService.instance.failsLeft;
}

class _BlackHoleScreenState extends State<BlackHoleScreen> {
  static final _backend = _BlackHoleBackend();

  bool _pinSet = false;
  bool _loaded = false;
  bool _unlocked = false;

  /// Local copy of the vault list — unhide removes a row here
  /// at once (Home persists it through [widget.onRemove]).
  late List<ChatItem> _chats;

  @override
  void initState() {
    super.initState();
    _chats = List<ChatItem>.of(widget.hiddenChats);
    _load();
  }

  Future<void> _load() async {
    await BlackHoleService.instance.ensureLoaded();
    if (!mounted) return;
    setState(() {
      _pinSet = BlackHoleService.instance.isPinSet;
      _loaded = true;
    });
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
    if (!_loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (!_unlocked) return _pinGate();
    return _vaultList();
  }

  /// The PIN gate: the app-lock screen itself (v1.8.1) — same
  /// aurora gradient, same digit boxes, same theme colours —
  /// with the Black Hole backend, the tall eye in the medallion,
  /// and Cancel closing the vault. Setup on first entry, unlock
  /// after that. Every entry shows this — no remembered unlock.
  Widget _pinGate() {
    final scheme = Theme.of(context).colorScheme;
    return AppLockScreen(
      mode: _pinSet ? AppLockMode.unlock : AppLockMode.setup,
      title: _pinSet ? 'Black Hole' : 'Set a Black Hole PIN',
      backend: _backend,
      medallion: RotatedBox(
        quarterTurns: 1,
        child: Icon(
          Icons.visibility_rounded,
          size: 30,
          color: scheme.primary.withValues(alpha: 0.75),
        ),
      ),
      setupSubtitle:
          'Numbers only — exactly 4 digits. This PIN only opens Black Hole. It is separate from App lock.',
      unlockSubtitle: 'Enter your Black Hole PIN.',
      onSuccess: () {
        if (!mounted) return;
        setState(() {
          _pinSet = true;
          _unlocked = true;
        });
      },
      onCancel: widget.onClose,
    );
  }

  /// The vault list: hidden chats, tap to open, trailing button
  /// to take one back out. Theme colours throughout, like every
  /// other screen — the bottom navbar below belongs to Home and
  /// was never hidden.
  Widget _vaultList() {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          tooltip: 'Back',
          onPressed: widget.onClose,
        ),
        title: const Text('Black Hole'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_rounded),
            tooltip: 'Black Hole settings',
            onPressed: _showChangePin,
          ),
        ],
      ),
      body: _chats.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Nothing in Black Hole yet.\nLong-press a chat, then Add to Black Hole.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: _chats.length,
              separatorBuilder: (_, _) => const Divider(height: 1, indent: 72),
              itemBuilder: (context, i) {
                final chat = _chats[i];
                final initial = chat.name.isNotEmpty
                    ? chat.name[0].toUpperCase()
                    : '?';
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
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    chat.lastMessage.isEmpty
                        ? '@${chat.username}'
                        : chat.lastMessage,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.remove_circle_outline_rounded),
                    tooltip: 'Remove from Black Hole',
                    onPressed: () => _removeChat(chat),
                  ),
                  onTap: () => widget.onOpenChat(chat),
                );
              },
            ),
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
