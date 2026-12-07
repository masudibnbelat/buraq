// Location: lib/screens/black_hole_screen.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/black_hole_service.dart';
import '../services/recovery_words.dart';
import '../utils/time_format.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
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
/// else in the app. Forgot PIN (v1.8.7, words since v1.8.8):
/// the gate offers it in unlock mode — the account's recovery
/// words (1-3, set at registration or in Settings), verified
/// on the server by a verify-only endpoint, then a new PIN.
/// Never the password-recovery endpoint: that one queues a new
/// account password.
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
    required this.username,
    required this.presence,
    required this.presencePulse,
    required this.pinnedIds,
    required this.onOpenChat,
    required this.onShowMenu,
    required this.onClose,
  });

  /// Hidden chats (Home's `_chats` filtered by `_hiddenIds`) —
  /// read straight from Home on every build, never copied
  /// locally, so a menu action (Remove from Black Hole, Delete)
  /// refreshes the vault list at once with no extra reload.
  final List<ChatItem> hiddenChats;

  /// The logged-in username (Home's `_owner`) — Forgot PIN
  /// verifies the recovery words against this account on the
  /// server; the vault never sees the words otherwise.
  final String username;

  /// Live online map (Home's `_presence`) — the vault row's dot
  /// reads exactly what the normal chat row's dot reads.
  final Map<String, bool> presence;

  /// Home's repeating pulse controller for the online dot.
  final Animation<double> presencePulse;

  /// Pinned chat ids (Home's `_pinnedIds`) — a pinned hidden
  /// chat keeps its pin mark, like the normal row.
  final Set<String> pinnedIds;

  /// Open a chat (Home's `_openChat` — pushes ChatScreen).
  final Future<void> Function(ChatItem) onOpenChat;

  /// The SAME long-press menu as a normal chat row (Home's
  /// `_showChatMenu`) — Pin / Archive / Remove from Black Hole /
  /// Delete chat. Home owns every action, so the vault needs no
  /// menu code of its own.
  final void Function(ChatItem) onShowMenu;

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

/// The Black Hole PIN gate, reusable outside the vault (v2.7.2):
/// the SAME AppLockScreen the vault itself shows — unlock mode
/// (setup mode on first entry, exactly like the vault), Black
/// Hole backend, tall eye medallion — pushed as a route. True
/// when the user unlocks it; false on Cancel / system back.
/// No new PIN screen is invented: this is the vault's own gate.
Future<bool> requestBlackHoleUnlock(BuildContext context) async {
  await BlackHoleService.instance.ensureLoaded();
  final pinSet = BlackHoleService.instance.isPinSet;
  final unlocked = await Navigator.push<bool>(
    context,
    MaterialPageRoute<bool>(
      builder: (routeCtx) => AppLockScreen(
        mode: pinSet ? AppLockMode.unlock : AppLockMode.setup,
        title: pinSet ? 'Black Hole' : 'Set a Black Hole PIN',
        backend: _BlackHoleBackend(),
        medallion: RotatedBox(
          quarterTurns: 1,
          child: Icon(
            Icons.visibility_rounded,
            size: 30,
            color: Theme.of(
              routeCtx,
            ).colorScheme.primary.withValues(alpha: 0.75),
          ),
        ),
        setupSubtitle:
            'Numbers only — exactly 4 digits. This PIN only opens Black Hole. It is separate from App lock.',
        unlockSubtitle: 'Enter your Black Hole PIN.',
        onSuccess: () => Navigator.pop(routeCtx, true),
        onCancel: () => Navigator.pop(routeCtx, false),
      ),
    ),
  );
  return unlocked ?? false;
}

/// Open a chat, or the Black Hole PIN gate first when the chat
/// is hidden (v2.7.2 — the backstop for every route into a chat:
/// the list filtering is the primary fix, this catches any
/// route the lists missed or any list gone stale). Returns true
/// when the chat was opened, false when the gate said no.
/// [alreadyUnlocked] is for the vault itself: it opens chats
/// from inside the unlocked vault, so it must not ask again.
Future<bool> openChatWithHiddenGate(
  BuildContext context,
  ChatItem chat, {
  required Future<void> Function(ChatItem) open,
  bool alreadyUnlocked = false,
}) async {
  if (!alreadyUnlocked && await BlackHoleService.isChatHidden(chat.id)) {
    if (!await requestBlackHoleUnlock(context)) return false;
  }
  await open(chat);
  return true;
}

class _BlackHoleScreenState extends State<BlackHoleScreen> {
  static final _backend = _BlackHoleBackend();

  bool _pinSet = false;
  bool _loaded = false;
  bool _unlocked = false;

  @override
  void initState() {
    super.initState();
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

  void _showChangePin() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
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
      // Forgot PIN (v1.8.7, words since v1.8.8): unlock mode
      // only — the lock screen shows the button only there. The
      // sheet verifies the account's recovery words (1-3) on
      // the server and, once they check out, lets the user set
      // a new PIN.
      onForgotPin: _showForgotPin,
    );
  }

  void _showForgotPin() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => _ForgotPinSheet(
        username: widget.username,
        onResetDone: () {
          Navigator.pop(ctx);
          if (!mounted) return;
          // The new PIN is already saved by the sheet — just
          // unlock the vault with it.
          setState(() {
            _pinSet = true;
            _unlocked = true;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Black Hole PIN reset.')),
          );
        },
      ),
    );
  }

  /// The vault list (v1.8.9): hidden chats as NORMAL chat rows —
  /// no minus button any more (the user asked it gone). Each row
  /// is the same layout as Home's `_chatTile`: presence dot on
  /// the avatar (green = online, grey = offline, live from
  /// Home's `_presence`), bold name (+ pin mark), last-message
  /// preview (clock icon for a sent request, like the main
  /// list), message time + unread badge. Tap opens the chat;
  /// long-press opens the SAME menu as a normal chat row (Pin /
  /// Archive / Remove from Black Hole / Delete chat) — Home owns
  /// every action. The vault is only a hidden place: nothing
  /// else about the rows differs from the main list. Theme
  /// colours throughout, like every other screen — the bottom
  /// navbar below belongs to Home and was never hidden.
  Widget _vaultList() {
    final chats = widget.hiddenChats;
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
      body: chats.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Nothing in Black Hole yet.\nLong-press a chat, then Add to Black Hole.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView.builder(
              itemCount: chats.length,
              itemBuilder: (context, i) => _vaultRow(chats[i]),
            ),
    );
  }

  /// One vault row — the normal chat row, value for value: the
  /// same % sizes (capped), the same styles, the same shared
  /// [PresenceAvatar] widget. No separators: the main list has
  /// none either. Groups get the same teal group icon as the
  /// main list (no presence dot for groups, same as there).
  Widget _vaultRow(ChatItem chat) {
    final scheme = Theme.of(context).colorScheme;
    final avatarRadius = math.min(Responsive.wPct(context, 0.08), 34.0);
    final nameSize = math.min(Responsive.wPct(context, 0.05), 20.0);
    final previewSize = math.min(Responsive.wPct(context, 0.042), 17.0);
    final timeSize = math.min(Responsive.wPct(context, 0.033), 13.0);
    final badgeRadius = math.min(Responsive.wPct(context, 0.032), 14.0);
    final badgeFontSize = math.min(Responsive.wPct(context, 0.032), 13.0);
    final pinSize = math.min(Responsive.wPct(context, 0.035), 16.0);
    final groupIconSize = math.min(Responsive.wPct(context, 0.045), 20.0);
    final dotSize = math.min(Responsive.wPct(context, 0.045), 18.0);
    final pinned = widget.pinnedIds.contains(chat.id);
    return ListTile(
      contentPadding: EdgeInsets.symmetric(
        vertical: Responsive.hPct(context, 0.012),
        horizontal: Responsive.wPct(context, 0.04),
      ),
      leading: chat.isGroup
          ? CircleAvatar(
              radius: avatarRadius,
              backgroundColor: Colors.teal,
              child: Icon(
                Icons.group_rounded,
                color: Colors.white,
                size: groupIconSize,
              ),
            )
          : PresenceAvatar(
              chat: chat,
              online: widget.presence[chat.username] ?? chat.online,
              pulse: widget.presencePulse,
              radius: avatarRadius,
              dotSize: dotSize,
            ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              chat.name,
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: scheme.onSurface,
                fontSize: nameSize,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (pinned) ...[
            const SizedBox(width: 4),
            Icon(
              Icons.push_pin_rounded,
              size: pinSize,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ],
      ),
      subtitle: chat.isRequest
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.schedule_rounded,
                  size: previewSize,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    chat.lastMessage,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: chat.unread > 0
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                      fontWeight: chat.unread > 0
                          ? FontWeight.w600
                          : FontWeight.normal,
                      fontSize: previewSize,
                    ),
                  ),
                ),
              ],
            )
          : Text(
              chat.lastMessage,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: chat.unread > 0
                    ? scheme.onSurface
                    : scheme.onSurfaceVariant,
                fontWeight: chat.unread > 0
                    ? FontWeight.w600
                    : FontWeight.normal,
                fontSize: previewSize,
              ),
            ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(
            TimeFormat.timeLabel(chat.time),
            style: TextStyle(
              fontSize: timeSize,
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (chat.unread > 0) ...[
            const SizedBox(height: 4),
            CircleAvatar(
              radius: badgeRadius,
              backgroundColor: scheme.primary,
              child: Text(
                '${chat.unread}',
                style: TextStyle(
                  color: scheme.onPrimary,
                  fontSize: badgeFontSize,
                ),
              ),
            ),
          ],
        ],
      ),
      onTap: () => widget.onOpenChat(chat),
      onLongPress: () => widget.onShowMenu(chat),
    );
  }
}

/// Shared bottom-sheet shell for the Black Hole sheets (v1.8.7):
/// rounded top, drag handle, title + subtitle — the same
/// language as the app's other modern sheets (chat menu,
/// profile edit). The sheet background is surfaceContainerHigh
/// and the fields below are filled, so inputs never blend
/// into the background.
class _VaultSheetShell extends StatelessWidget {
  const _VaultSheetShell({
    required this.title,
    required this.subtitle,
    required this.child,
  });
  final String title;
  final String subtitle;
  final Widget child;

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
              title,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.05), 20.0),
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.006)),
            Text(
              subtitle,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                color: scheme.onSurfaceVariant,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            child,
          ],
        ),
      ),
    );
  }
}

/// Filled input decoration (v1.8.7) — the app's modern input
/// language (recovery / auth screens): a filled rounded box
/// with no underline, so the field lifts off the sheet
/// background instead of blending into it like plain text did.
InputDecoration _vaultFieldDecoration({required String label, IconData? icon}) {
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

/// One 4-digit PIN field for the vault sheets.
class _VaultPinField extends StatelessWidget {
  const _VaultPinField({
    required this.controller,
    required this.label,
    required this.icon,
  });
  final TextEditingController controller;
  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      obscureText: true,
      obscuringCharacter: '•',
      keyboardType: TextInputType.number,
      maxLength: 4,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: _vaultFieldDecoration(label: label, icon: icon),
    );
  }
}

/// Error line with an icon, in the theme error colour.
Widget _vaultError(String message, ColorScheme scheme) {
  return Row(
    children: [
      Icon(Icons.error_outline_rounded, size: 16, color: scheme.error),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          message,
          style: TextStyle(fontSize: 13, color: scheme.error),
        ),
      ),
    ],
  );
}

/// Change PIN — the ONLY Black Hole setting, and it lives only
/// here, inside the vault. Verifies the current PIN first.
/// Redesigned (v1.8.7): filled rounded fields on a lifted
/// sheet — the old plain-underline fields blended into the
/// sheet background. Behaviour is identical.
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

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return _VaultSheetShell(
      title: 'Change Black Hole PIN',
      subtitle: 'Separate from App lock — this PIN only opens Black Hole.',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _VaultPinField(
            controller: _currentCtrl,
            label: 'Current PIN',
            icon: Icons.lock_rounded,
          ),
          SizedBox(height: Responsive.hPct(context, 0.012)),
          _VaultPinField(
            controller: _newCtrl,
            label: 'New PIN',
            icon: Icons.lock_outline_rounded,
          ),
          SizedBox(height: Responsive.hPct(context, 0.012)),
          _VaultPinField(
            controller: _confirmCtrl,
            label: 'Confirm new PIN',
            icon: Icons.lock_outline_rounded,
          ),
          if (_error != null) ...[
            SizedBox(height: Responsive.hPct(context, 0.012)),
            _vaultError(_error!, scheme),
          ],
          SizedBox(height: Responsive.hPct(context, 0.02)),
          BuraqPillButton(
            label: 'Change PIN',
            onPressed: _busy ? null : _submit,
            variant: BuraqPillVariant.primary,
            fullWidth: true,
            large: true,
            busy: _busy,
          ),
        ],
      ),
    );
  }
}

/// Forgot Black Hole PIN (v1.8.7, words since v1.8.8): two
/// steps in one sheet.
/// Step 1 — the recovery words (1-3, set at registration or
/// in Settings), checked on the server by POST
/// /recovery/verify-phrase (verify-only: it changes NOTHING
/// about the account — the password-recovery confirm must
/// never be used here, it queues a new password). Step 2 —
/// set a new 4-digit PIN, saved straight into the vault store.
/// No words set on the account → the server says so plainly
/// ("set your recovery words in Settings first").
/// The words live only in this sheet's controller — never
/// logged, never persisted — and are cleared the moment they
/// verify. The keyboard is told not to learn them
/// (no autocorrect, no suggestions).
class _ForgotPinSheet extends StatefulWidget {
  const _ForgotPinSheet({required this.username, required this.onResetDone});
  final String username;
  final VoidCallback onResetDone;

  @override
  State<_ForgotPinSheet> createState() => _ForgotPinSheetState();
}

class _ForgotPinSheetState extends State<_ForgotPinSheet> {
  final _wordsCtrl = TextEditingController();
  final _newCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  bool _verified = false;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _wordsCtrl.dispose();
    _newCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _verifyWords() async {
    final wordsErr = validateRecoveryWords(_wordsCtrl.text);
    if (wordsErr != null) {
      setState(() => _error = wordsErr);
      return;
    }
    final words = normalizeRecoveryWords(_wordsCtrl.text);
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      await ApiClient().recoveryVerifyWords(
        username: widget.username,
        recoveryWords: words,
      );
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
    // Verified — the words have done their job; drop them now.
    _wordsCtrl.clear();
    setState(() {
      _busy = false;
      _verified = true;
    });
  }

  Future<void> _saveNewPin() async {
    final next = _newCtrl.text;
    final confirm = _confirmCtrl.text;
    if (next.length != 4 || confirm.length != 4) {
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
    final ok = await BlackHoleService.instance.setPin(next);
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) {
      widget.onResetDone();
    } else {
      setState(() => _error = 'PIN must be exactly 4 digits.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return _VaultSheetShell(
      title: _verified ? 'Set a new PIN' : 'Forgot Black Hole PIN',
      subtitle: _verified
          ? 'Words correct — set a new 4-digit PIN.'
          : 'Enter the recovery words you set for this account (1-3 words). They only prove it is you — nothing about your account changes.',
      child: _verified ? _newPinForm(scheme) : _wordsForm(scheme),
    );
  }

  Widget _wordsForm(ColorScheme scheme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _wordsCtrl,
          decoration: _vaultFieldDecoration(
            label: 'Recovery words (1-3 words)',
            icon: Icons.key_rounded,
          ),
          textCapitalization: TextCapitalization.none,
          autocorrect: false,
          enableSuggestions: false,
          maxLines: 2,
          minLines: 1,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _verifyWords(),
        ),
        if (_error != null) ...[
          SizedBox(height: Responsive.hPct(context, 0.012)),
          _vaultError(_error!, scheme),
        ],
        SizedBox(height: Responsive.hPct(context, 0.02)),
        BuraqPillButton(
          label: 'Verify words',
          onPressed: _busy ? null : _verifyWords,
          variant: BuraqPillVariant.primary,
          fullWidth: true,
          large: true,
          busy: _busy,
        ),
      ],
    );
  }

  Widget _newPinForm(ColorScheme scheme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _VaultPinField(
          controller: _newCtrl,
          label: 'New PIN',
          icon: Icons.lock_outline_rounded,
        ),
        SizedBox(height: Responsive.hPct(context, 0.012)),
        _VaultPinField(
          controller: _confirmCtrl,
          label: 'Confirm new PIN',
          icon: Icons.lock_outline_rounded,
        ),
        if (_error != null) ...[
          SizedBox(height: Responsive.hPct(context, 0.012)),
          _vaultError(_error!, scheme),
        ],
        SizedBox(height: Responsive.hPct(context, 0.02)),
        BuraqPillButton(
          label: 'Save new PIN',
          onPressed: _busy ? null : _saveNewPin,
          variant: BuraqPillVariant.primary,
          fullWidth: true,
          large: true,
          busy: _busy,
        ),
      ],
    );
  }
}
