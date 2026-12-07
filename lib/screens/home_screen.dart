import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/avatar_cache.dart';
import '../services/call_service.dart';
import '../services/group_call_service.dart';
import '../services/chat_mute.dart';
import '../services/chat_service.dart';
import '../services/disappearing_timer.dart';
import '../services/group_meta.dart';
import '../services/photo_key_service.dart';
import '../services/chat_store.dart';
import '../services/friend_requests.dart';
import '../services/local_db.dart';
import '../services/media_downloader.dart';
import '../services/app_updater.dart';
import '../services/notification_service.dart';
import '../services/share_service.dart';
import '../services/story_service.dart';
import '../theme/app_theme.dart';
import '../utils/time_format.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'black_hole_screen.dart';
import 'calls_screen.dart';
import 'chat_screen.dart';
import 'group_call_screen.dart';
import 'group_create_screen.dart';
import 'profile_screen.dart';
import 'qr_scan_screen.dart';
import 'qr_view_screen.dart';
import 'share_screen.dart';
import 'update_screen.dart';
import 'invite_sheet.dart';
import 'settings_screen.dart';
import 'stories_screen.dart';

/// Shared route observer (v1.8.5): the Chats tab subscribes so a
/// return to Home — from ANY pushed screen, not just chats opened
/// via _openChat — reloads the inbox. Without it a request sent
/// from search → profile → chat never appeared in the list until
/// something else (accept, reconnect, restart) reloaded it.
/// Registered on the app's MaterialApp in main.dart. Defined here
/// (not main.dart) because main.dart already imports this file —
/// the other way round would be a circular import.
final RouteObserver<PageRoute<dynamic>> routeObserver =
    RouteObserver<PageRoute<dynamic>>();

/// Home: Chats, Story, Settings. Stories live on their own Story
/// tab (cards, tap to watch full-screen) — the bubble row on the
/// Chats tab is gone. Calls have no tab any more: calls are still
/// started from a chat or a profile, and the active-call screen
/// (CallScreen) is untouched.
/// Chat list starts EMPTY except one built-in chat, "Note to self"
/// (local only). No demo chats, no "Live" card — the search icon in
/// the header IS the username search.
/// New chats appear only when you start one.
///
/// NAV BUG FIX: the tab pages are created ONCE in initState and kept
/// in `_pages`, and each page is a StatefulWidget with its own state.
/// Previously the pages were rebuilt inside build() on every setState,
/// so tapping one tab re-created every page and animated all of them.
/// Now only the selected destination animates.
///
/// Bottom nav: custom, not NavigationBar — the selected tab's pill
/// covers icon + label together, with generous padding and a 250 ms
/// animation (NavigationBar's indicator only wraps the icon). The
/// bar is TALL on purpose: big touch targets, big pill.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.themeController,
    required this.onLogout,
    required this.onAccountGone,
  });
  final ThemeController themeController;
  final VoidCallback onLogout;

  /// Warm-resume reset signal (v1.6.7, main.dart): bumped when
  /// the app comes back after actually being backgrounded. Home
  /// resets to the Chats tab; a fresh mount already starts at
  /// tab 0, so this only matters for a live HomeScreen.
  static final resetToChatsSignal = ValueNotifier<int>(0);

  static void requestResetToChats() => resetToChatsSignal.value++;

  /// The server says the account is gone (v1.1.20) — forwarded to
  /// Settings; the app clears only the dead session, never wipes.
  final VoidCallback onAccountGone;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tab = 0;
  late final List<Widget> _pages;

  /// Key to the chats page (v1.6.7): the warm-resume reset below
  /// needs to reach into ChatListPage and put its filter back to
  /// All + clear the search.
  final _chatListKey = GlobalKey<_ChatListPageState>();

  /// Bumped on every Settings-tab tap: Settings smoothly scrolls
  /// back to the top (v1.4.5).
  final _settingsScrollSignal = ValueNotifier<int>(0);

  static const _tabs = [
    // Messenger-style bubble (blue + white bolt when selected —
    // custom _MessengerIcon below, not the plain bubble).
    (Icons.chat_bubble_outline_rounded, Icons.chat_bubble_rounded, 'Chats'),
    // Story "Cards" icon (custom _StoryCardsIcon below, not the
    // plain auto_stories icons — same placeholder pattern as Chats:
    // the tuple icons are never rendered for this tab).
    (Icons.auto_stories_outlined, Icons.auto_stories_rounded, 'Story'),
    (Icons.settings_outlined, Icons.settings_rounded, 'Settings'),
  ];

  @override
  void initState() {
    super.initState();
    HomeScreen.resetToChatsSignal.addListener(_onResetToChats);
    // REJOIN AFTER SWIPE-AWAY (v1.4.13): if the app process died
    // mid-call (Recents swipe / OS kill), CallService saved the
    // live call — rejoin the SAME call now (the other side sees at
    // most a brief interruption, never a hangup) and show the call
    // screen. Home only mounts when unlocked + logged in, so this
    // never runs under the lock screen. No-ops when there is no
    // fresh saved call.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_maybeRejoinCall());
      unawaited(_maybeReportStaleShare());
      // v2.7.1: background story prefetch — Home only mounts when
      // logged in, so this runs on every app open: friends' and
      // own stories download into app-private storage, so tapping
      // any story opens instantly, even offline. Fire-and-forget;
      // the run guard in StoryService dedupes repeat calls (the
      // stories tab's feed load triggers it again on refresh).
      final token = AuthService.instance.token;
      if (token != null && token.isNotEmpty) {
        unawaited(StoryService.prefetchFeedStories(token));
      }
    });
    _pages = <Widget>[
      ChatListPage(
        key: _chatListKey,
        onLogout: widget.onLogout,
        themeController: widget.themeController,
      ),
      const StoryTabScreen(),
      SettingsScreen(
        themeController: widget.themeController,
        onLogout: widget.onLogout,
        onAccountGone: widget.onAccountGone,
        scrollTopSignal: _settingsScrollSignal,
      ),
    ];
  }

  /// Warm-resume reset (v1.6.7): the app was backgrounded and
  /// came back — wherever the user left it (Settings tab, a
  /// Request filter, a pushed chat), it lands on the Chats list
  /// with the All filter. Main pops the pushed routes; this
  /// resets the tab + the inbox filter/search.
  void _onResetToChats() {
    if (!mounted) return;
    if (_tab != 0) setState(() => _tab = 0);
    _chatListKey.currentState?.resetToInbox();
    // v1.6.10: a warm resume is a new chance to discover an
    // update published since the last launch — re-check GitHub
    // and start the background download if one is out. This
    // only runs on a real backgrounding (main.dart gates the
    // signal), never for in-app resumes.
    _chatListKey.currentState?.checkForUpdateOnResume();
  }

  Future<void> _maybeRejoinCall() async {
    final rejoined = await CallService.instance.tryRejoinPersistedCall();
    if (!mounted) return;
    // v1.4.15: show the full call screen again when a call is live
    // but no CallScreen is open — either because this relaunch
    // rejoined a call that died with the process (`rejoined`), or
    // because the engine survived a PiP dismiss / activity teardown
    // but the widget tree was rebuilt and the live call lost its
    // screen. Guarded by CallScreen.isOpen, so this can never
    // stack a second call screen on top of the live one.
    if (CallScreen.isOpen) return;
    if (rejoined ||
        CallService.instance.status.value == CallStatus.calling ||
        CallService.instance.status.value == CallStatus.connected) {
      Navigator.of(
        context,
      ).push(MaterialPageRoute(builder: (_) => const CallScreen()));
    }
  }

  /// v1.4.14: a host share that was live when the app process died
  /// (Force Stop / OS kill) cannot be resumed — the capture is
  /// gone. Tell the user plainly instead of leaving them wondering
  /// why the viewers see nothing.
  Future<void> _maybeReportStaleShare() async {
    final kind = await ShareService.instance.consumeStaleHostShare();
    if (!mounted || kind == null) return;
    // v1.7.6: the kind is a ShareKind name now — screen, camera
    // or microphone (the old ternary called a microphone share a
    // screen share).
    final label = switch (kind) {
      'camera' => 'camera',
      _ => 'screen',
    };
    showInfoSnack(
      context,
      'Your $label share ended when the app was closed. Start it again to share.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: IndexedStack(index: _tab, children: _pages),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            color: scheme.surface,
            border: Border(
              top: BorderSide(color: scheme.outlineVariant, width: 1),
            ),
          ),
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.wPct(context, 0.02),
            vertical: Responsive.hPct(context, 0.016),
          ),
          child: Row(
            children: [
              for (var i = 0; i < _tabs.length; i++)
                Expanded(child: _navItem(i, scheme)),
            ],
          ),
        ),
      ),
    );
  }

  /// One bottom-nav destination: an animated pill that wraps the
  /// icon AND the label. Selected = filled pill with generous
  /// padding; unselected = transparent.
  Widget _navItem(int index, ColorScheme scheme) {
    final selected = _tab == index;
    final (icon, selectedIcon, label) = _tabs[index];
    return GestureDetector(
      onTap: () {
        setState(() => _tab = index);
        // Tapping Chats (v2.5.7): every arrival on the Chats
        // tab lands on the plain inbox — All filter + search
        // cleared (resetToInbox also closes the vault, v1.8.7:
        // leaving the vault locks it). A no-op when the vault
        // is not open.
        if (index == 0) _chatListKey.currentState?.resetToInbox();
        // Tapping Settings (re-)opens it at the top (v1.4.5).
        if (index == 2) _settingsScrollSignal.value++;
      },
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeInOut,
        // Small fixed padding (was 4% of width + 2% gap): the
        // "Settings" pill overflowed by 0.904 px on narrow phones.
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        decoration: BoxDecoration(
          color: selected ? scheme.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(28),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 250),
              child: index == 0
                  // Messenger bubble, drawn from the user's exact
                  // SVG (see _MessengerBubblePainter below): solid
                  // blue when selected, grey outline when not.
                  ? _MessengerIcon(
                      key: ValueKey(selected),
                      color: selected
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                      filled: selected,
                    )
                  : index == 1
                  // Story "Cards" icon, drawn from the user's
                  // exact SVG (see _StoryCardsPainter below):
                  // same active/inactive colours as the other
                  // tabs' stock icons.
                  ? _StoryCardsIcon(
                      key: ValueKey(selected),
                      color: selected
                          ? scheme.onPrimaryContainer
                          : scheme.onSurfaceVariant,
                    )
                  : Icon(
                      selected ? selectedIcon : icon,
                      key: ValueKey(selected),
                      size: 24,
                      color: selected
                          ? scheme.onPrimaryContainer
                          : scheme.onSurfaceVariant,
                    ),
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeInOut,
              child: selected
                  ? Row(
                      children: [
                        const SizedBox(width: 6),
                        Text(
                          label,
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    HomeScreen.resetToChatsSignal.removeListener(_onResetToChats);
    _settingsScrollSignal.dispose();
    super.dispose();
  }
}

/// The Chats tab: stories row + username search + real chat list +
/// friend requests + groups. Owns the shared WebSocket connection
/// (idempotent connect) and the incoming-message subscription.
class ChatListPage extends StatefulWidget {
  const ChatListPage({
    super.key,
    required this.onLogout,
    required this.themeController,
  });
  final VoidCallback onLogout;
  final ThemeController themeController;

  @override
  State<ChatListPage> createState() => _ChatListPageState();
}

/// Inbox filter pills under the search bar (v1.1.26, People added
/// v1.4.2): All / People / Group / Request.
enum _InboxFilter { all, people, group, request }

class _ChatListPageState extends State<ChatListPage>
    with SingleTickerProviderStateMixin, RouteAware, WidgetsBindingObserver {
  final _searchCtrl = TextEditingController();
  // v1.6.7: the search field's OWN focus node. It never had one
  // before, so when the route above it popped (a chat whose
  // message field was focused, the app-lock PIN field, a dialog),
  // Flutter's focus traversal handed focus to the only TextField
  // on Home — the search bar — and the keyboard popped up on
  // opening Chats without any tap. With an explicit node the
  // field is unfocused on mount / on return (see _clearSearch)
  // and only ever focuses when the user taps it.
  final _searchFocus = FocusNode();
  Timer? _searchTimer;
  // Local-first search query (v1.4.17): lowercased, '@' stripped.
  // The inbox list filters on this at once, every keystroke — the
  // server check below is only for the Suggestions section.
  String _searchQuery = '';
  bool? _found;
  bool _searchBusy = false;
  String? _searchError;
  // Whether the "notifications are off" prompt has been shown this
  // launch (v1.1.30 — it must never pop twice in one session).
  bool _notificationsPromptShown = false;

  // Background update (v1.6.7): the completed dialog is shown
  // once per finished download, only over Home itself.
  bool _updateDialogShowing = false;
  bool _completedUpdatePending = false;
  String? _seenCompletedPath;

  // Live search result's avatar (cached profile, if they have one).
  String? _searchAvatarUrl;
  // Live search result's SAVED photo file (offline avatar, v1.1.27).
  String? _searchAvatarPath;
  // Which pill is selected under the search bar.
  _InboxFilter _filter = _InboxFilter.all;

  // Call-history rows written by CallService (v1.1.35): refresh
  // the inbox preview at once instead of only on the next return
  // from a chat.
  StreamSubscription<ChatMessage>? _callHistorySub;
  // Profile-refresh retry state (v1.1.35, inbox avatars): the
  // launch-time refresh alone fails whenever Render is still
  // waking up, so a failed run retries (bounded).
  Timer? _profileRetryTimer;
  int _profileRetryCount = 0;
  bool _refreshingProfiles = false;

  // Who is typing right now (username -> last typing frame time).
  // ChatService.typingFrom only fires inside a chat before this —
  // the inbox list never showed it. Expired after 4s by the timer.
  final Map<String, DateTime> _typing = {};
  StreamSubscription<String>? _typingSub;
  Timer? _typingTimer;

  // Presence on the Home list (v1.5.9): username -> online right
  // now. Seeded from the GET /presence endpoint (server 0.6.11),
  // then live from ChatService.presence broadcasts, re-polled
  // every 60s like the chat header. The tile reads this map, not
  // ChatItem.online — the map survives every _reloadFromStore,
  // while the copy helpers (_withLast/_withAvatar) rebuild
  // ChatItems and would otherwise drop the live value.
  final Map<String, bool> _presence = {};
  StreamSubscription<Map<String, dynamic>>? _presenceSub;
  Timer? _presenceTimer;
  late final AnimationController _presencePulse;
  bool _presenceFetching = false;
  DateTime? _presenceFetchedAt;

  // Cached public profiles (display name + has_avatar) for every
  // contact, so avatars + names work offline. Refreshed from the
  // server in the background when online.
  Map<String, CachedProfile> _profiles = {};

  // Saved photo files per username (v1.1.27, AvatarCache): the
  // offline inbox avatar. Loaded from SQLite in _reloadFromStore
  // and refreshed by _refreshProfiles when online.
  Map<String, String> _avatarPaths = {};

  // Smooth auto-follow (v1.1.35): the list is newest-first, so a
  // new message lands at the top — glide there instead of jumping.
  final ScrollController _listController = ScrollController();

  // First-open scroll (v1.4.5): the very first time the inbox shows
  // after an app launch, glide to the top (offset 0, newest chats)
  // — once only. Leaving the inbox and coming back later in the
  // same session keeps the scroll position exactly where it was
  // (the stable list key above makes that possible).
  bool _didFirstScroll = false;

  /// Glide to the top once, after the first load lays the list out.
  /// A no-op when already at the top.
  void _scrollToTopOnce() {
    if (_didFirstScroll) return;
    _didFirstScroll = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_listController.hasClients) return;
      if (_listController.offset <= 0) return;
      _listController.animateTo(
        0,
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOut,
      );
    });
  }

  /// Glide to the top on EVERY arrival at the inbox (v2.5.8) —
  /// warm resume, Chats-tab tap, back from a pushed screen — so
  /// the newest chats and their typing dots are always in view.
  /// Unlike [_scrollToTopOnce] this is not once-only. A no-op
  /// when already at the top or before the list lays out.
  void _scrollToTopForced() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_listController.hasClients) return;
      if (_listController.offset <= 0) return;
      _listController.animateTo(
        0,
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOut,
      );
    });
  }

  // Real chats only: accepted + outgoing-pending, from local state.
  List<ChatItem> _chats = <ChatItem>[];
  // Pinned chat ids (long-press a chat to pin/unpin).
  Set<String> _pinnedIds = {};
  // Archived chats: hidden from the main list, shown under "Archived".
  Set<String> _archivedIds = {};
  // Black Hole chats (v1.7.10): hidden from the main list AND
  // from Archived. They live ONLY in the Black Hole vault — the
  // Hidden filter pill is gone — behind the vault's own PIN.
  Set<String> _hiddenIds = {};
  // Deleted groups: no leave-group endpoint exists, so a deleted
  // group is remembered locally and skipped when groups reload
  // from the server (1-1 deletes instead forget the contact in
  // FriendRequestStore — see _deleteChat).
  Set<String> _deletedGroupIds = {};
  bool _showArchived = false;
  // + button animation (v1.4.10): true while the New chat/group
  // sheet is open — the + rotates 45° into an ×, then back.
  bool _newSheetOpen = false;
  // v1.6.0 (Bug 3): in-flight Accept guard — a double-tap used to
  // send two 'accept' envelopes (new UUID each) and push two
  // stacked ChatScreens.
  bool _accepting = false;
  // Local display-name overrides, set from inside a chat.
  Map<String, String> _displayNames = {};
  StreamSubscription<LiveMessage>? _incomingSub;

  /// Group-meta sync (v1.8.9 / server 1.0.4): a member changed a
  /// group (rename, photo, members, nickname) — refresh the group
  /// list from /groups/mine at once.
  StreamSubscription<String>? _groupMetaSub;

  /// Reload generation (v1.4.35): _reloadFromStore is fired on
  /// every return from a chat, every call-history row, accept and
  /// group-create — and it awaits SQLite + prefs + the network, so
  /// two runs routinely overlap. Without a guard the SLOWER, older
  /// run finishes last and overwrites the list with its stale
  /// snapshot: rows jump order, the list visibly re-sorts itself
  /// seconds after coming back, and the whole inbox looks like it
  /// "disappears and comes back" by itself (user's video,
  /// 12:48:10-12: devil 4th, then last, then 4th again). Every
  /// reload captures the generation it started in and applies its
  /// setState only if it is still the latest.
  int _reloadSeq = 0;

  ChatItem get _noteToSelf => ChatItem(
    id: 'note-to-self',
    name: 'Note to self',
    username: '',
    lastMessage: 'Your private notes, on this phone only',
    time: DateTime.now(),
    avatarColor: Colors.teal,
  );

  @override
  void initState() {
    super.initState();
    // Vault background lock (v1.8.7): observe the lifecycle so
    // the vault closes the moment the app backgrounds — see
    // didChangeAppLifecycleState below.
    WidgetsBinding.instance.addObserver(this);
    // Owner for the SQLite contacts mirror (v1.1.26).
    final me = AuthService.instance.username;
    if (me != null && me.isNotEmpty) {
      FriendRequestStore.instance.setOwner(me);
    }
    _reloadFromStore();
    final auth = AuthService.instance;
    if (auth.isLoggedIn && auth.token != null) {
      ChatService.instance.connect(auth.token!, username: auth.username ?? '');
    }
    _incomingSub = ChatService.instance.incoming.listen(_onIncoming);
    // Group-meta sync (v1.8.9 / server 1.0.4): a member changed a
    // group — refresh the list from the server at once, so a
    // rename / photo change / new member shows without reopening.
    _groupMetaSub = ChatService.instance.groupMetaChanged.listen((_) {
      if (mounted) unawaited(_loadGroupsInBackground());
    });
    // Call-history rows (connected / missed) written by
    // CallService: refresh the inbox preview at once instead of
    // only on the next return from a chat.
    _callHistorySub = CallService.instance.callHistoryRows.listen((_) {
      if (mounted) unawaited(_reloadFromStore());
    });
    // Profiles (avatars): the socket connecting means the server
    // is awake — re-run the profile refresh then. The launch-time
    // refresh alone fails whenever Render is still waking up (the
    // profile call times out at 20 s, the server needs ~50 s to
    // wake), and nothing ever retried it, so inbox photos never
    // appeared for the whole session even though the photo exists
    // on the server.
    ChatService.instance.connected.addListener(_onConnectedChanged);
    // Typing in the LIST (v1.1.26): a typing frame updates the
    // tile subtitle to "typing…" and expires after 4s.
    _typingSub = ChatService.instance.typingFrom.listen((username) {
      if (!mounted || username.isEmpty) return;
      setState(() => _typing[username] = DateTime.now());
    });
    _typingTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final cutoff = DateTime.now().subtract(const Duration(seconds: 4));
      final stale = _typing.entries
          .where((e) => e.value.isBefore(cutoff))
          .map((e) => e.key)
          .toList();
      if (stale.isNotEmpty) {
        setState(() {
          for (final k in stale) {
            _typing.remove(k);
          }
        });
      }
    });
    // Presence dots on the Home list (v1.5.9): the same green
    // dot as the chat header. The pulse controller drives the
    // ring-only pulse on every row's dot (one controller for the
    // whole list — the dot itself never moves, only its ring).
    _presencePulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    _presenceSub = ChatService.instance.presence.listen((p) {
      if (!mounted) return;
      final username = p['username'] as String? ?? '';
      if (username.isEmpty) return;
      final online = p['online'] as bool? ?? false;
      // Only rows on screen care — a broadcast for a stranger
      // must not rebuild the list.
      if (!_chats.any((c) => c.username == username) &&
          !_presence.containsKey(username)) {
        return;
      }
      if (_presence[username] == online) return;
      setState(() => _presence[username] = online);
    });
    // Re-poll while Home is open: the broadcast covers connect /
    // disconnect, this covers a missed frame (same 60s rhythm as
    // the chat header).
    _presenceTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => _refreshPresence(),
    );
    unawaited(_refreshPresence());
    // Incoming calls: show the call screen even from inside a chat.
    CallService.instance.ensureListening();
    CallService.instance.incoming.addListener(_onIncomingCall);
    // Incoming GROUP calls (v1.4.12) + incoming share invites:
    // both arrive as ValueNotifiers — Home is the screen that is
    // always mounted while logged in, so it owns the push/banner.
    GroupCallService.instance.incoming.addListener(_onIncomingGroupCall);
    ShareService.instance.incomingInvite.addListener(_onShareInvite);
    // In-app update: check GitHub once per launch; when a newer
    // release is out, offer it here. A failed check stays silent.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // v1.6.7: never open Chats with the search field focused —
      // focus can fall through here from the lock screen's PIN
      // field (autofocus) when Home mounts after unlock.
      _searchFocus.unfocus();
      _checkForAppUpdate();
      unawaited(_checkNotificationsEnabled());
    });
    // v1.6.7: a background update download finishing while Home
    // is mounted shows the completed dialog (see _onUpdaterChanged).
    AppUpdater.instance.downloadChanged.addListener(_onUpdaterChanged);
  }

  /// Notifications blocked at OS level (v1.1.30): the foreground
  /// path is correct — _onIncoming calls showMessage for every chat
  /// that is not open, the channel is Importance.high with the
  /// default sound, the icon exists, POST_NOTIFICATIONS is in the
  /// manifest — but when the user turned Buraq's notifications off
  /// in Settings (or denied the permission), the system drops
  /// every banner silently and the app never knew. Check once per
  /// launch, a few seconds after Home mounts so the startup
  /// permission dialog has been answered first; if off, say so
  /// plainly and offer the settings page in one tap. "Not now" is
  /// remembered, so this never nags.
  Future<void> _checkNotificationsEnabled() async {
    if (_notificationsPromptShown) return;
    _notificationsPromptShown = true;
    await Future.delayed(const Duration(seconds: 3));
    if (!mounted) return;
    bool enabled;
    try {
      enabled = await NotificationService.instance.areNotificationsEnabled();
    } catch (_) {
      return;
    }
    if (enabled || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('notifications_off_prompt_dismissed_v1') ?? false) {
      return;
    }
    if (!mounted) return;
    final open = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Notifications are off'),
        content: const Text(
          'tabut can\'t show new-message or incoming-call banners while notifications are off. Turn them on to hear new messages and calls.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Not now'),
          ),
          // v1.7.0: shared pill — primary (confirm side;
          // "Not now" stays a quiet TextButton).
          BuraqPillButton(
            label: 'Open settings',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.primary,
          ),
        ],
      ),
    );
    if (open == true) {
      await NotificationService.instance.openNotificationSettings();
    } else if (mounted) {
      await prefs.setBool('notifications_off_prompt_dismissed_v1', true);
    }
    // v1.6.10: a background download may have finished while
    // this prompt was up — the completed dialog defers while a
    // dialog is open (ModalRoute.isCurrent), and nothing else
    // re-triggers it, so offer it now that Home is on top again.
    if (mounted) _maybeShowCompletedUpdate();
  }

  /// Entry update modal (v1.4.7): as soon as the app opens and an
  /// update is available, the modern update dialog shows at once
  /// with two buttons — "Skip update" (records the version, so it
  /// does not nag again for it) and "Update". A skipped version
  /// never shows again on entry; a newer one still does.
  ///
  /// v1.6.7 — BACKGROUND DOWNLOAD: no dialog here any more. When
  /// an update is found, the APK starts downloading silently in
  /// the background (screen kept awake by AppUpdater); the
  /// completed dialog appears when it finishes — see
  /// [_onUpdaterChanged] / [_maybeShowCompletedUpdate]. A
  /// download that finished in an earlier run is offered at once
  /// via [AppUpdater.pendingCompletedUpdate], before the auto
  /// check below runs.
  ///
  /// v1.6.10 — this runs on EVERY launch AND on every warm
  /// resume after a real backgrounding (see
  /// [checkForUpdateOnResume]): the old code only ran it from
  /// initState, so returning to a backgrounded app never checked
  /// at all, and the (now removed) 24h throttle swallowed the
  /// rest of the day. [_updateCheckRunning] stops two runs
  /// overlapping (cold launch + a fast resume racing it).
  bool _updateCheckRunning = false;

  Future<void> _checkForAppUpdate() async {
    if (_updateCheckRunning) return;
    _updateCheckRunning = true;
    try {
      await _checkForAppUpdateLocked();
    } finally {
      _updateCheckRunning = false;
    }
  }

  Future<void> _checkForAppUpdateLocked() async {
    final pending = await AppUpdater.instance.pendingCompletedUpdate();
    if (pending != null && mounted) {
      if (await AppUpdater.instance.isVersionSkipped(pending.version)) {
        return;
      }
      _completedUpdatePending = true;
      _maybeShowCompletedUpdate();
      return;
    }
    // v1.6.7: a background download that failed on an earlier run
    // is retried at once — never make the user wait for the retry.
    final failed = await AppUpdater.instance.failedBackgroundVersion();
    if (failed != null && mounted) {
      final retry = await AppUpdater.instance.checkForUpdate();
      // Whatever the latest is now — the failed version or a
      // newer one — download it; only fall through when the check
      // itself found nothing to download.
      if (retry != null &&
          mounted &&
          !await AppUpdater.instance.isVersionSkipped(retry.version)) {
        unawaited(AppUpdater.instance.startBackgroundDownload(retry));
        return;
      }
    }
    final info = await AppUpdater.instance.checkOncePerLaunch();
    if (info == null || !mounted) return;
    if (await AppUpdater.instance.isVersionSkipped(info.version)) return;
    unawaited(AppUpdater.instance.startBackgroundDownload(info));
  }

  /// Warm-resume re-check (v1.6.10): called from HomeScreen's
  /// reset-to-Chats path, which main.dart only fires after a
  /// REAL backgrounding (paused/hidden — never for a permission
  /// dialog, picker or call return, and never while a call or
  /// share is live). Clears the once-per-launch guard first, or
  /// the cold launch would have already spent it and this call
  /// would return null without ever asking GitHub. The check
  /// itself is silent and the download is silent; the completed
  /// dialog can only appear over Home itself (see
  /// [_maybeShowCompletedUpdate]), so this can never pop a
  /// dialog over a chat or a call. A download already running
  /// for the same version is joined, never duplicated (see
  /// [AppUpdater.startBackgroundDownload]).
  void checkForUpdateOnResume() {
    if (!mounted) return;
    AppUpdater.instance.resetLaunchCheck();
    unawaited(_checkForAppUpdate());
  }

  /// A background download just finished (v1.6.7): remember it
  /// and offer the completed dialog. Fires on every progress
  /// tick, so only the null → path transition acts.
  void _onUpdaterChanged() {
    final u = AppUpdater.instance;
    final path = u.backgroundDownloadedPath;
    final info = u.backgroundUpdate;
    if (path == null || info == null) return;
    if (path == _seenCompletedPath) return;
    _seenCompletedPath = path;
    _completedUpdatePending = true;
    _maybeShowCompletedUpdate();
  }

  /// Show the "Download complete" dialog (v1.6.7): only over
  /// Home itself — never on top of an open chat, a call, or
  /// another dialog/sheet. When the user is elsewhere the
  /// pending flag keeps it, and it shows on the return to Home
  /// (see [_openChat]). Hiding it clears the flag: the user
  /// hid it on purpose, and Settings still offers Install.
  Future<void> _maybeShowCompletedUpdate() async {
    if (!_completedUpdatePending || _updateDialogShowing || !mounted) return;
    final u = AppUpdater.instance;
    final info = u.backgroundUpdate;
    if (info == null || u.backgroundDownloadedPath == null) return;
    if (await u.isVersionSkipped(info.version)) {
      _completedUpdatePending = false;
      return;
    }
    // Re-check after the await above: the page may have gone
    // away while the prefs read ran — never use context then.
    if (!mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _updateDialogShowing = true;
    await showUpdateDialog(
      context,
      knownUpdate: info,
      onSkip: (v) => AppUpdater.instance.markVersionSkipped(v),
    );
    _updateDialogShowing = false;
    if (mounted) _completedUpdatePending = false;
  }

  void _onIncomingGroupCall() {
    if (!GroupCallService.instance.incoming.value) return;
    if (!NotificationService.isAppInForeground) return;
    GroupCallService.instance.incoming.value = false;
    if (!mounted) return;
    final svc = GroupCallService.instance;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => GroupCallScreen(
          groupId: svc.groupId,
          groupName: svc.groupName,
          members: svc.knownMembers,
          isVideo: svc.isVideo,
        ),
      ),
    );
  }

  /// A share invite arrived over the socket (v1.4.12): the old code
  /// set ShareService.incomingInvite and NOTHING ever read it, so
  /// the peer never knew a share was waiting — the host had to
  /// send the link by hand. Rebuild so the banner below appears.
  void _onShareInvite() {
    if (!mounted) return;
    setState(() {});
  }

  void _onIncomingCall() {
    if (!CallService.instance.incoming.value) return;
    // Backgrounded? Do NOT push — there is no foreground Navigator
    // to push on, and clearing the flag here would leave the
    // notification tap with nothing to open. The notification
    // (main.dart tap handler / resume handler) owns it instead.
    if (!NotificationService.isAppInForeground) return;
    CallService.instance.incoming.value = false;
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CallScreen()),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // (v1.8.5) Subscribe to the Home route so didPopNext fires
    // on every return to the inbox (see routeObserver above).
    final route = ModalRoute.of(context);
    if (route is PageRoute<dynamic>) routeObserver.subscribe(this, route);
  }

  @override
  void didPopNext() {
    // (v1.8.5) Back on Home from any pushed screen — a chat, a
    // profile, Settings — the inbox rebuilds from SQLite, so a
    // request sent from search → profile → chat is in the list
    // at once instead of waiting for an accept / reconnect /
    // restart. Cheap + idempotent (guarded by _reloadSeq), and
    // _openChat's own reload after this is a harmless duplicate.
    // (v2.5.7) Coming back to Chats also resets the inbox —
    // All filter + search cleared — so the list is never left
    // sitting on a stale filter from wherever the user was.
    if (mounted) {
      resetToInbox();
      unawaited(_reloadFromStore());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    routeObserver.unsubscribe(this);
    AppUpdater.instance.downloadChanged.removeListener(_onUpdaterChanged);
    _searchTimer?.cancel();
    _typingTimer?.cancel();
    _profileRetryTimer?.cancel();
    _eyeSingleTapTimer?.cancel();
    _listController.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _incomingSub?.cancel();
    _groupMetaSub?.cancel();
    _typingSub?.cancel();
    _presenceSub?.cancel();
    _presenceTimer?.cancel();
    _presencePulse.dispose();
    _callHistorySub?.cancel();
    ChatService.instance.connected.removeListener(_onConnectedChanged);
    CallService.instance.incoming.removeListener(_onIncomingCall);
    GroupCallService.instance.incoming.removeListener(_onIncomingGroupCall);
    ShareService.instance.incomingInvite.removeListener(_onShareInvite);
    super.dispose();
  }

  /// Vault background lock (v1.8.7): the moment the app is
  /// backgrounded the vault closes — and closing IS locking
  /// (the gate has no remembered unlock, so the next open asks
  /// for the PIN again). Closing here, not only on resume, also
  /// keeps the hidden chats out of the recents thumbnail.
  /// 'inactive' is deliberately NOT here — it also fires for
  /// in-app dialogs, the image picker and permission sheets,
  /// which are not "leaving the app" (same rule as main.dart).
  /// The warm-resume path is covered too: main pops routes and
  /// Home's reset signal calls resetToInbox, which also closes
  /// the vault — so a resume lands on Chats either way.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _closeBlackHole();
    }
  }

  /// Socket just connected (server awake): profiles that failed
  /// to load at launch get another chance now.
  void _onConnectedChanged() {
    if (!ChatService.instance.connected.value || !mounted) return;
    // Force the photo re-download (v1.4.12): a contact may have
    // changed their photo while this phone was offline — the normal
    // 5-minute freshness window would keep showing the old one.
    unawaited(_refreshProfiles(force: true));
    // Presence too: a reconnect can mean missed broadcasts.
    unawaited(_refreshPresence(force: true));
  }

  /// Presence fetch (v1.5.9, 1-1 chats only): one GET /presence
  /// per contact, in parallel, each silent on failure — an old
  /// server (no endpoint) or a dead network just leaves the grey
  /// dot instead of a wrong green one. Throttled to once per 30s
  /// unless [force]d (reconnect / first load), so a reload storm
  /// never hammers the endpoint (it is rate-limited server-side).
  /// v1.6.0: pending outgoing requests are 1-1 chats too — their
  /// dot must show, so isRequest chats are included here.
  Future<void> _refreshPresence({bool force = false}) async {
    if (_presenceFetching) return;
    final now = DateTime.now();
    if (!force &&
        _presenceFetchedAt != null &&
        now.difference(_presenceFetchedAt!).inSeconds < 30) {
      return;
    }
    final usernames = _chats
        .where((c) => !c.isGroup && c.username.isNotEmpty)
        .map((c) => c.username)
        .toSet()
        .toList();
    if (usernames.isEmpty) return;
    _presenceFetching = true;
    try {
      final results = await Future.wait(
        usernames.map((u) async {
          try {
            final data = await ApiClient().getPresence(u);
            return MapEntry(u, data['online'] as bool? ?? false);
          } catch (_) {
            return null;
          }
        }),
      );
      if (!mounted) return;
      var changed = false;
      for (final e in results) {
        if (e == null) continue;
        if (_presence[e.key] != e.value) {
          _presence[e.key] = e.value;
          changed = true;
        }
      }
      _presenceFetchedAt = now;
      if (changed) setState(() {});
    } finally {
      _presenceFetching = false;
    }
  }

  String get _owner => AuthService.instance.username ?? '';

  /// Avatar URL for a 1-1 contact from the cached profile (null
  /// when they have no photo — UserAvatar shows the initial).
  String? _avatarUrlFor(String username) {
    if (username.isEmpty) return null;
    final p = _profiles[username];
    if (p == null || !p.hasAvatar) return null;
    return ApiClient().avatarUrl(username);
  }

  /// Saved photo file for a 1-1 contact (null when no photo has
  /// been saved yet — the offline avatar, v1.1.27).
  String? _avatarPathFor(String username) {
    if (username.isEmpty) return null;
    return _avatarPaths[username];
  }

  /// The saved photo as a File for UserAvatar (null = no saved
  /// photo — it falls back to the network URL, then the initial).
  File? _avatarFileFor(String username) {
    final path = _avatarPathFor(username);
    return path == null ? null : File(path);
  }

  /// v1.1.26 — the inbox is built from the SQLite contacts table,
  /// never from a live server call and never from prefs alone. The
  /// contacts row carries the REAL last message + time + unread
  /// count, so the list shows the last message, survives offline,
  /// survives restart, and survives logout + login. The
  /// FriendRequestStore lists are only the migration/fallback
  /// source. Groups load in the background below and are merged
  /// in when they arrive.
  Future<void> _reloadFromStore() async {
    // v1.4.35: stale-run guard (see _reloadSeq) — an older reload
    // that finishes after a newer one must change nothing.
    final seq = ++_reloadSeq;
    // v1.4.12 — the inbox must NEVER vanish on a network issue.
    // The old code awaited FriendRequestStore.load() unguarded: if
    // that threw, the whole reload died and _chats stayed empty, so
    // the inbox looked "gayeb" until the next successful reload.
    // The list is built from SQLite below regardless of what fails
    // up here.
    final store = FriendRequestStore.instance;
    try {
      await store.load();
    } catch (_) {}
    final prefs = await SharedPreferences.getInstance();
    final names = <String, String>{};
    for (final k in prefs.getKeys()) {
      if (!k.startsWith(ChatScreen.displayNameKeyPrefix)) continue;
      final v = prefs.getString(k);
      if (v != null && v.isNotEmpty) {
        names[k.substring(ChatScreen.displayNameKeyPrefix.length)] = v;
      }
    }
    final pinned = (prefs.getStringList('pinned_chats_v1') ?? []).toSet();
    final archived = (prefs.getStringList('archived_chats_v1') ?? []).toSet();
    final hidden = (prefs.getStringList('hidden_chats_v1') ?? []).toSet();
    final deletedGroups = (prefs.getStringList('deleted_group_chats_v1') ?? [])
        .toSet();
    // _chatFor reads _displayNames — point it at the fresh map
    // before building the list (first launch used to show raw
    // usernames until the second reload).
    _displayNames = names;
    Map<String, CachedProfile> profiles = {};
    try {
      profiles = await LocalDb.instance.getAllProfiles();
    } catch (_) {}
    _profiles = profiles;
    // Saved photo files (v1.1.27): only paths whose file is
    // actually on disk count — a stale DB row never shows a
    // broken image.
    final avatarPaths = <String, String>{};
    for (final entry in profiles.entries) {
      try {
        final path = await AvatarCache.instance.localPath(entry.key);
        if (path != null) avatarPaths[entry.key] = path;
      } catch (_) {}
    }
    _avatarPaths = avatarPaths;
    final owner = _owner;
    List<ContactRow> rows = [];
    try {
      rows = await LocalDb.instance.getContacts(owner);
    } catch (_) {}
    final chats = <ChatItem>[];
    if (rows.isNotEmpty) {
      for (final r in rows) {
        if (r.kind == 'group') {
          if (deletedGroups.contains(r.chatId)) continue;
          // Group photo (v1.8.9): the URL comes from the cached
          // server photo version (written by
          // _loadGroupsInBackground on every refresh) — the
          // contacts table never stored it, so without this the
          // first paint after a reload showed the fallback icon
          // until the background refresh landed.
          final hasPhoto = prefs.getBool('group_photo_${r.groupId}') ?? false;
          final photoVersion = prefs.getInt('group_photo_v_${r.groupId}') ?? 0;
          // Photo E2EE (v2.3.0): make sure the group photo key is
          // held — if not, members are asked for it (rate-limited,
          // so calling this on every list rebuild is harmless).
          if (hasPhoto && r.groupId != null) {
            unawaited(
              PhotoKeyService.instance.ensureGroupPhotoKey(
                r.groupId!,
                r.members,
              ),
            );
          }
          chats.add(
            ChatItem(
              id: r.chatId,
              name: r.name.isNotEmpty ? r.name : 'Group',
              username: '',
              lastMessage: r.lastMessage.isEmpty
                  ? '${r.members.length} member${r.members.length == 1 ? '' : 's'}'
                  : r.lastMessage,
              time: r.lastTimeMs > 0 ? r.lastTime : DateTime.now(),
              unread: r.unread,
              avatarColor: Colors.teal,
              isGroup: true,
              groupId: r.groupId,
              members: r.members,
              avatarUrl: hasPhoto && r.groupId != null
                  ? ApiClient().groupPhotoUrl(r.groupId!, photoVersion)
                  : null,
            ),
          );
          continue;
        }
        // Incoming requests live in the Requests section (built
        // from FriendRequestStore.incomingList), not as chat rows.
        if (r.kind == 'request' && store.hasIncoming(r.username)) continue;
        final isOutgoing =
            store.outgoingPending.contains(r.username) &&
            !store.accepted.contains(r.username);
        final last = r.lastMessage.isNotEmpty
            ? r.lastMessage
            : isOutgoing
            ? 'Request sent — waiting for a reply'
            : 'Tap to open chat';
        chats.add(
          ChatItem(
            id: r.chatId,
            name: names[r.username] ?? r.name,
            username: r.username,
            lastMessage: last,
            time: r.lastTimeMs > 0 ? r.lastTime : DateTime.now(),
            unread: r.unread,
            avatarColor: Colors.teal,
            isRequest: isOutgoing,
            // Presence (v1.5.9): seed from the live map so the
            // header shows the right dot on first open; the tile
            // itself reads the map, which updates live.
            online: _presence[r.username] ?? false,
            avatarUrl: _avatarUrlFor(r.username),
            avatarPath: _avatarPathFor(r.username),
          ),
        );
      }
      // Any accepted/outgoing contact the contacts table does not
      // know yet (migration race) still shows — and is mirrored in.
      for (final u in store.accepted) {
        if (!chats.any((c) => c.username == u)) {
          chats.add(_chatFor(u, 'Tap to open chat'));
        }
      }
      for (final u in store.outgoingPending) {
        if (!store.accepted.contains(u) && !chats.any((c) => c.username == u)) {
          chats.add(
            _chatFor(u, 'Request sent — waiting for a reply', isRequest: true),
          );
        }
      }
    } else {
      chats.addAll([
        for (final u in store.accepted) _chatFor(u, 'Tap to open chat'),
        for (final u in store.outgoingPending)
          if (!store.accepted.contains(u))
            _chatFor(u, 'Request sent — waiting for a reply', isRequest: true),
      ]);
    }
    // Real last message (v1.1.26): a row that only has the
    // placeholder gets its last message + time from the SQLite
    // message history, so the list preview is the actual last
    // message even for chats whose last message arrived while
    // the app was closed. (v1.1.35, bug 4): the message history
    // is the source of truth — whenever it holds a message NEWER
    // than the contacts row's time, the preview follows it, so a
    // call-history row written straight to ChatStore (connected /
    // missed call) can never leave a stale preview behind.
    // (v1.4.29): prune disappearing messages FIRST, and drop a
    // preview whose text is no longer in the history at all —
    // that is a message that expired inside the chat while the
    // contacts row kept its text (the "notification gece?"
    // mismatch: 9h-old text, 1h disappearing timer, inside the
    // chat only system rows were left). Groups are pruned here
    // too; their preview is rebuilt below by
    // _loadGroupsInBackground from the same pruned store.
    final disappearing = <String, int>{};
    for (var i = 0; i < chats.length; i++) {
      // v1.4.35: a newer reload started while this one was still
      // awaiting SQLite — abandon this stale run, it must not
      // overwrite the newer list.
      if (seq != _reloadSeq) return;
      final c = chats[i];
      final isPlaceholder =
          c.lastMessage == 'Tap to open chat' ||
          c.lastMessage == 'Request sent — waiting for a reply' ||
          c.lastMessage.isEmpty;
      // (v1.8.5) A declined request keeps its 'Request declined'
      // preview: the history only holds my sent message, so the
      // !inHistory branch below would otherwise overwrite the
      // decline with my own text and the decline would be
      // invisible in the list.
      final isDeclined = c.lastMessage == FriendRequestStore.declinedPreview;
      try {
        final secs = prefs.getInt('chat_disappearing_secs_${c.id}') ?? 0;
        if (secs > 0) disappearing[c.id] = secs;
        final msgs = secs > 0
            ? await ChatStore.instance.pruneExpired(c.id, secs)
            : await ChatStore.instance.load(c.id);
        if (c.isGroup) continue;
        if (msgs.isNotEmpty) {
          final m = msgs.last;
          // v1.4.42: the preview is the media-kind label
          // ("🎤 Voice message", "📷 Photo") for a text-less
          // message — never the raw kind name ("voice") and never
          // the generic "New message".
          final lastLabel = previewLabelFor(m.text, m.mediaKind ?? m.kind.name);
          final inHistory = msgs.any(
            (x) =>
                previewLabelFor(x.text, x.mediaKind ?? x.kind.name) ==
                c.lastMessage,
          );
          if (!isDeclined &&
              (isPlaceholder || m.time.isAfter(c.time) || !inHistory)) {
            chats[i] = _withLast(c, lastLabel, m.time);
          }
        } else if (!isPlaceholder && !isDeclined) {
          // Everything expired: the preview must not keep
          // showing the deleted text.
          chats[i] = _withLast(c, 'Tap to open chat', c.time);
        }
      } catch (_) {}
    }
    // Newest first (pinned rows are lifted in build()).
    chats.sort((a, b) => b.time.compareTo(a.time));
    if (!mounted || seq != _reloadSeq) return;
    // v2.0.6: seed the live auto-delete tag values with the list.
    DisappearingTimers.seed(disappearing);
    setState(() {
      _profiles = profiles;
      _avatarPaths = avatarPaths;
      _displayNames = names;
      _pinnedIds = pinned;
      _archivedIds = archived;
      _hiddenIds = hidden;
      _deletedGroupIds = deletedGroups;
      _chats = chats;
    });
    _scrollToTopOnce();
    // Presence dots (v1.5.9): the list is rebuilt, so the fresh
    // usernames get a presence fetch (throttled inside).
    unawaited(_refreshPresence());
    await _loadGroupsInBackground(seq);
    unawaited(_refreshProfiles(seq: seq));
  }

  /// Same chat, new last message + time (ChatItem fields are final).
  ChatItem _withLast(ChatItem c, String text, DateTime time) => ChatItem(
    id: c.id,
    name: c.name,
    username: c.username,
    lastMessage: text,
    time: time,
    unread: c.unread,
    avatarColor: c.avatarColor,
    isGroup: c.isGroup,
    groupId: c.groupId,
    members: c.members,
    isRequest: c.isRequest,
    // Presence (v1.5.9): a rebuilt row keeps its live dot.
    online: c.online,
    avatarUrl: c.avatarUrl,
    avatarPath: c.avatarPath,
  );

  /// Background profile refresh (online only): has_avatar +
  /// display name per 1-1 contact, cached into SQLite profiles —
  /// and the photo itself downloaded + saved by AvatarCache
  /// (v1.1.27), so the inbox photo survives going offline.
  /// setState only when something actually changed, so the list
  /// does not rebuild on every refresh.
  Future<void> _refreshProfiles({bool force = false, int? seq}) async {
    // Never run two refreshes at once (launch + socket-connect
    // can fire together): the second call just returns.
    if (_refreshingProfiles) return;
    _refreshingProfiles = true;
    try {
      await _refreshProfilesInner(force: force, seq: seq);
    } finally {
      _refreshingProfiles = false;
    }
  }

  Future<void> _refreshProfilesInner({bool force = false, int? seq}) async {
    final usernames = _chats
        .where((c) => !c.isGroup && c.username.isNotEmpty)
        .map((c) => c.username)
        .toSet();
    if (usernames.isEmpty) return;
    var changed = false;
    var anyFailed = false;
    for (final u in usernames) {
      try {
        final data = await ApiClient().getProfile(u);
        final has = data['has_avatar'] as bool? ?? false;
        final display = data['display_name'] as String?;
        final old = _profiles[u];
        if (old == null || old.hasAvatar != has || old.displayName != display) {
          changed = true;
          final p = CachedProfile(
            username: u,
            displayName: display,
            hasAvatar: has,
          );
          _profiles[u] = p;
          unawaited(LocalDb.instance.setProfile(p));
        }
        // Save the photo itself (no-op when a fresh file already
        // exists; deletes the file when the photo is gone).
        final path = await AvatarCache.instance.refresh(u, has, force: force);
        if (path != _avatarPaths[u]) {
          changed = true;
          if (path == null) {
            _avatarPaths.remove(u);
          } else {
            _avatarPaths[u] = path;
          }
        }
      } catch (_) {
        // Offline / unknown user: keep the cached profile + photo.
        anyFailed = true;
      }
    }
    if (changed) _profileRetryCount = 0;
    // v1.4.35: a stale profile refresh (started by an older
    // reload) must not rewrite the list after a newer reload
    // already laid it out.
    if (changed && mounted && (seq == null || seq == _reloadSeq)) {
      setState(() {
        _chats = _chats
            .map(
              (c) => c.isGroup
                  ? c
                  : _withAvatar(
                      c,
                      _avatarUrlFor(c.username),
                      _avatarPathFor(c.username),
                    ),
            )
            .toList();
      });
    }
    // A failed run (usually the server still waking up) retries
    // once after 30 s, up to 3 times — the old code never retried,
    // so one failed launch meant no inbox photos all session.
    if (anyFailed && mounted && _profileRetryCount < 3) {
      _profileRetryCount++;
      _profileRetryTimer?.cancel();
      _profileRetryTimer = Timer(const Duration(seconds: 30), () {
        if (mounted) unawaited(_refreshProfiles());
      });
    }
  }

  ChatItem _withAvatar(ChatItem c, String? avatarUrl, [String? avatarPath]) =>
      ChatItem(
        id: c.id,
        name: c.name,
        username: c.username,
        lastMessage: c.lastMessage,
        time: c.time,
        unread: c.unread,
        avatarColor: c.avatarColor,
        isGroup: c.isGroup,
        groupId: c.groupId,
        members: c.members,
        isRequest: c.isRequest,
        // Presence (v1.5.9): a rebuilt row keeps its live dot.
        online: c.online,
        avatarUrl: avatarUrl,
        avatarPath: avatarPath ?? c.avatarPath,
      );

  /// Groups from the server. Runs after the local list is already
  /// on screen, and merges the fresh groups in, replacing any
  /// stale group rows. v1.1.26: every group is also upserted into
  /// the SQLite contacts table, so groups survive offline — a
  /// failed fetch (offline) now keeps the cached groups instead
  /// of silently dropping them from the list.
  ///
  /// v1.4.35 — the merge used to BLINDLY replace every group row
  /// and append the groups at the END of the list, while
  /// _reloadFromStore had just sorted the same list by time: two
  /// successive setStates with two different orderings, so rows
  /// visibly jumped around (and the list looked like it vanished
  /// and came back) seconds after every return from a chat — the
  /// user's video, 12:48:10-12. It also rebuilt each group row
  /// with `when = createdAt` whenever the group had no local
  /// messages, regressing a group's time below the contacts-row
  /// time the reload had just used, which re-sorted the group
  /// again. Now: groups merge IN PLACE, a group with no local
  /// messages keeps its existing row (name/members updated, time
  /// + preview preserved), the merged list is sorted by time like
  /// the reload's list, and setState runs only when something
  /// actually changed. A stale run (see _reloadSeq) changes
  /// nothing.
  ///
  /// v2.5.1: the merge is a UNION, not a replace — a cached
  /// group the server list omits stays (see the merge below).
  /// The server list only ever updates or adds groups now.
  Future<void> _loadGroupsInBackground([int? seq]) async {
    final token = AuthService.instance.token;
    if (token == null) return;
    final groupChats = <ChatItem>[];
    try {
      final data = await ApiClient().myGroups(token);
      final groups = data['groups'] as List? ?? [];
      for (final g in groups) {
        final map = g as Map<String, dynamic>;
        final id = map['group_id'] as String? ?? '';
        if (id.isEmpty) continue;
        // Deleted group: stays gone across reloads (see _deleteChat).
        if (_deletedGroupIds.contains('group-$id')) continue;
        final members = (map['members'] as List? ?? [])
            .map((e) => e.toString())
            .toList();
        final createdAt = DateTime.fromMillisecondsSinceEpoch(
          ((map['created_at'] as num?)?.toInt() ?? 0) * 1000,
        );
        final name = map['name'] as String? ?? 'Group';
        // Group photo + nicknames (v1.8.9): the server is the
        // source of truth now. The photo version is cached in
        // prefs so _reloadFromStore can paint the photo on the
        // first pass, before this refresh runs; nicknames sync
        // into GroupMeta so bubbles + the member list agree.
        final hasPhoto = map['has_photo'] as bool? ?? false;
        final photoVersion = (map['photo_version'] as num?)?.toInt() ?? 0;
        final photoUrl = hasPhoto
            ? ApiClient().groupPhotoUrl(id, photoVersion)
            : null;
        final nicknames = <String, String>{
          for (final e in (map['nicknames'] as Map? ?? {}).entries)
            e.key.toString(): e.value.toString(),
        };
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool('group_photo_$id', hasPhoto);
          await prefs.setInt('group_photo_v_$id', photoVersion);
        } catch (_) {}
        unawaited(GroupMeta.load(id).then((m) => m.syncNicknames(nicknames)));
        // The row already on screen, if any: its time + preview
        // are the truth when this group has no local messages —
        // never regress them to createdAt (see above).
        final existing = _chats.where((c) => c.id == 'group-$id').toList();
        final existingRow = existing.isEmpty ? null : existing.first;
        final existingUnread = existingRow?.unread ?? 0;
        // Last message from local history, else the member count.
        var last = '${members.length} member${members.length == 1 ? '' : 's'}';
        DateTime when = createdAt;
        var hasHistory = false;
        try {
          final msgs = await ChatStore.instance.load('group-$id');
          if (msgs.isNotEmpty) {
            hasHistory = true;
            final m = msgs.last;
            last = previewLabelFor(m.text, m.mediaKind ?? m.kind.name);
            when = m.time;
          }
        } catch (_) {}
        if (!hasHistory && existingRow != null) {
          // No local history: keep the row that is already on
          // screen (time + preview), only the name/members can
          // change. A group that never had a message still shows
          // its member count, as before.
          groupChats.add(
            ChatItem(
              id: existingRow.id,
              name: name,
              username: '',
              lastMessage: existingRow.lastMessage,
              time: existingRow.time,
              unread: existingUnread,
              avatarColor: Colors.teal,
              isGroup: true,
              groupId: id,
              members: members,
              avatarUrl: photoUrl,
            ),
          );
          // v2.5.2: persist the row too — this `continue` used
          // to skip the SQLite upsert below, so a group whose
          // row only ever came from this merge was never cached
          // on the phone and vanished in airplane mode (user's
          // video, 2026-12-06 09:47). Upsert with the row's own
          // preview/time, never the member-count text — that
          // would clobber a real preview.
          unawaited(
            LocalDb.instance.updateLastMessage(
              _owner,
              'group-$id',
              text: existingRow.lastMessage,
              time: existingRow.time,
              name: name,
              kind: 'group',
              groupId: id,
              members: members,
            ),
          );
          continue;
        }
        groupChats.add(
          ChatItem(
            id: 'group-$id',
            name: name,
            username: '',
            lastMessage: last,
            time: when,
            unread: existingUnread,
            avatarColor: Colors.teal,
            isGroup: true,
            groupId: id,
            members: members,
            avatarUrl: photoUrl,
          ),
        );
        // Cache the group in SQLite so it shows offline too.
        unawaited(
          LocalDb.instance.updateLastMessage(
            _owner,
            'group-$id',
            text: last,
            time: when,
            name: name,
            kind: 'group',
            groupId: id,
            members: members,
          ),
        );
      }
    } catch (_) {
      // Offline: cached groups (from the contacts table) stay.
      return;
    }
    if (!mounted || (seq != null && seq != _reloadSeq)) return;
    // One ordering rule, same as _reloadFromStore: newest first.
    // The old code appended groups at the end regardless of time,
    // so the list re-sorted itself after every group refresh.
    //
    // v2.5.1 — UNION MERGE, never a replace (user's video,
    // 2026-12-06 06:11): the first launch showed EEE + Hudai
    // from the SQLite cache, but the second launch showed only
    // "Note to self" — the background /groups/mine refresh had
    // returned fewer groups than the cache (empty list on a
    // waking / wrong-DB server) and the old merge
    // `[...nonGroups, ...serverGroups]` dropped every cached
    // group the server did not mention. A group leaves this
    // list only when the user deletes it locally
    // (deleted_group_chats_v1, already filtered above) — never
    // because a server list omitted it. So: cached groups stay
    // unless the server has a fresher row for them; server
    // groups with no cached row are added.
    final byId = <String, ChatItem>{
      for (final g in groupChats) g.id: g,
    };
    final keptGroups = <ChatItem>[];
    for (final c in _chats.where((c) => c.isGroup)) {
      if (_deletedGroupIds.contains(c.id)) continue;
      keptGroups.add(byId[c.id] ?? c);
    }
    for (final g in groupChats) {
      if (!keptGroups.any((c) => c.id == g.id)) keptGroups.add(g);
    }
    final merged = [..._chats.where((c) => !c.isGroup), ...keptGroups]
      ..sort((a, b) => b.time.compareTo(a.time));
    // No-op when nothing changed: no rebuild, no scroll jump, no
    // flicker. The Pinned/Note-to-self section is built in build()
    // from a getter, never from this list, so it can never be
    // dropped by a reload.
    String sig(ChatItem c) =>
        '${c.id}|${c.name}|${c.lastMessage}|'
        '${c.time.millisecondsSinceEpoch}|${c.unread}|'
        '${c.members.join(',')}|${c.avatarUrl ?? ''}';
    if (merged.map(sig).join('\n') == _chats.map(sig).join('\n')) {
      return;
    }
    setState(() {
      _chats = merged;
    });
  }

  ChatItem _chatFor(
    String username,
    String lastMessage, {
    bool isRequest = false,
  }) => ChatItem(
    id: 'live-$username',
    name: _displayNames[username] ?? username,
    username: username,
    lastMessage: lastMessage,
    time: DateTime.now(),
    avatarColor: Colors.teal,
    // Presence (v1.5.9): seed from the live map.
    online: _presence[username] ?? false,
    avatarUrl: _avatarUrlFor(username),
    avatarPath: _avatarPathFor(username),
    // (v1.8.5) A fallback row for a request I sent is a pending
    // request row too — the clock in the tile depends on it.
    isRequest: isRequest,
  );

  void _onIncoming(LiveMessage msg) {
    final me = AuthService.instance.username;
    // Group event (v1.9.0): a member changed the group — the
    // server fans the event out to EVERY member, actor included,
    // so the actor's own phone gets its row too. That is why
    // this runs BEFORE the self-drop below (an event from me is
    // still addressed to the group, not a peer message), and
    // before NOTIFY (an event never buzzes or plays a tone).
    // The row lands in the group's history + list preview,
    // like the accept / decline rows for 1-1 chats.
    if (msg.kind == 'group-event' &&
        msg.groupId != null &&
        msg.text.isNotEmpty) {
      final groupId = msg.groupId!;
      final groupChatId = 'group-$groupId';
      final row = ChatMessage(
        id: msg.id.isEmpty ? 'event-$groupId-${msg.text.hashCode}' : msg.id,
        chatId: groupChatId,
        text: msg.text,
        isMine: false,
        time: msg.time,
        kind: MessageKind.system,
      );
      unawaited(() async {
        await ChatStore.instance.upsert(groupChatId, row);
        unawaited(_reloadFromStore());
      }());
      // Preview + unread, only while the group is still in the
      // list — a removed member's phone drops the group, and
      // their remove-event row must not bring it back.
      if (_chats.any((c) => c.groupId == groupId)) {
        _upsertGroup(
          groupId,
          msg.text,
          unread: ChatService.currentOpenChatId == groupChatId ? 0 : 1,
        );
      }
      return;
    }
    if (msg.fromUsername.isEmpty || msg.fromUsername == me) return;
    final store = FriendRequestStore.instance;
    // Which chat this message belongs to — the same id ChatScreen
    // loads history from, so a message saved here is exactly what
    // opening the chat shows later.
    final isGroupMsg = msg.kind == 'group' && msg.groupId != null;
    final chatId = isGroupMsg
        ? 'group-${msg.groupId!}'
        : 'live-${msg.fromUsername}';
    final from = msg.fromUsername;
    // v1.4.42: a message arriving while its chat is OPEN is already
    // read — it updates the preview but must never bump the unread
    // badge. The old code bumped unread: 1 on every arrival, so
    // messages read inside the open chat still showed a badge on
    // Home, sitting on the preview of my own reply sent after them.
    final chatIsOpen = ChatService.currentOpenChatId == chatId;
    // DIAG (v1.1.32): release-visible — proves Home saw the
    // message and whether a notification was attempted for it.
    print(
      'Buraq: incoming from=$from chat=$chatId '
      'notify=${ChatService.currentOpenChatId != chatId}',
    );

    // Chat-delete for everyone (v1.6.7): the peer deleted this
    // whole chat — a 'delete' envelope with {"chat_delete":
    // true} (see LiveMessage.isChatDelete). Delete it locally
    // exactly like my own Delete for me, and never a bubble,
    // never a notification, never a tone. This runs BEFORE the
    // notify block below. Local-only: it must NOT send a delete
    // back (see _deleteChatById).
    if (msg.isChatDelete) {
      unawaited(_deleteChatById(chatId, from));
      return;
    }

    // NOTIFY (v1.1.14): buzz whenever this chat is NOT the one on
    // screen — backgrounded, on Home, or inside a different chat.
    // The old code only notified when backgrounded, so a message
    // arriving while the user was anywhere else in the app was
    // silent. No buzz for the chat currently open.
    if (ChatService.currentOpenChatId != chatId) {
      // Muted group (v1.4.12): no notification for this group.
      // _onIncoming is sync, so the mute check runs in a
      // fire-and-forget block — the message save below never waits
      // on it.
      unawaited(() async {
        var muted = false;
        if (isGroupMsg && msg.groupId != null) {
          try {
            muted = (await GroupMeta.load(msg.groupId!)).muted;
          } catch (_) {}
        } else if (!isGroupMsg) {
          // Muted 1-1 chat (v1.9.3): the same local per-chat
          // mute as groups — the profile's Mute chat card
          // sets it (ChatMute, the 1-1 twin of GroupMeta).
          try {
            muted = await ChatMute.isMuted(from);
          } catch (_) {}
        }
        if (!muted) {
          unawaited(
            NotificationService.instance.showMessage(
              senderName: from,
              preview: previewLabelFor(msg.text, msg.mediaKind),
              chatId: chatId,
            ),
          );
        }
      }());
    } else {
      // v1.4.14: the message arrived while this chat is OPEN — no
      // notification is shown, so nothing would sound. Play the
      // phone's selected message tone once (same tone the
      // notification channel would have played).
      unawaited(NotificationService.instance.playMessageTone());
    }

    // Missed call (stored by the server when the call signal found
    // this phone offline, delivered on the next connect): a system
    // row in the chat list, NOT a friend request — the caller may
    // not be an accepted contact yet. Routed through
    // CallService.recordMissedCall (v1.1.35): it drops the row
    // while the call is still ringing from this peer (premature —
    // the server stores the row at offer time), drops it when the
    // call was answered, and dedups re-delivered stored envelopes
    // (same id, or same label within 90 s) — the ~5 stacked rows
    // for one call. The row + preview update + unread bump all
    // happen inside; a dropped envelope changes nothing.
    if (msg.kind == 'missed-call') {
      final label = msg.text.isNotEmpty ? msg.text : 'Missed voice call';
      final isVideo = label.toLowerCase().contains('video');
      unawaited(
        CallService.instance.recordMissedCall(
          peer: from,
          label: label,
          envelopeId: msg.id,
          time: msg.time,
          isVideo: isVideo,
          unreadDelta: 1,
        ),
      );
      return;
    }
    if (msg.kind == 'accept') {
      // v1.6.0 (Bug 4): markAccepted must land BEFORE the reload
      // and the reload must actually run — the old code never
      // awaited the mark and only _upsertChat'd, which rebuilds
      // the row via _withLast() copying isRequest: true, so the
      // stale pending row survived until the next reload.
      // (_onIncoming is sync, so the ordered awaits live in a
      // fire-and-forget block instead of inline awaits.)
      final row = ChatMessage(
        id: msg.id.isEmpty ? 'accept-$from' : msg.id,
        chatId: chatId,
        text: '@$from accepted your request',
        isMine: false,
        time: msg.time,
        kind: MessageKind.system,
      );
      unawaited(() async {
        await store.markAccepted(from);
        await ChatStore.instance.upsert(chatId, row);
        unawaited(_reloadFromStore());
      }());
      return;
    }
    // Declined (v1.6.0, Bug 1): the peer declined my request.
    // Un-stick the requester: clear the outgoing-pending flag
    // and show "Request declined" instead of the pending banner
    // forever. A later message from me is a fresh request.
    // (v1.8.5) The chat STAYS in my list with that preview — a
    // decline never removes it. A system row goes into the
    // history too, like the accept row, so the decline is
    // visible inside the chat as well, even when the chat was
    // closed when it arrived. Deterministic id, deduped by
    // upsert, exactly like 'accept'.
    if (msg.kind == 'decline') {
      final row = ChatMessage(
        id: msg.id.isEmpty ? 'decline-$from' : msg.id,
        chatId: chatId,
        text: '@$from declined your request',
        isMine: false,
        time: msg.time,
        kind: MessageKind.system,
      );
      unawaited(() async {
        await store.clearOutgoing(from);
        await ChatStore.instance.upsert(chatId, row);
        _touchContact(
          'live-$from',
          FriendRequestStore.declinedPreview,
          DateTime.now(),
          username: from,
        );
        unawaited(_reloadFromStore());
      }());
      return;
    }

    // Delete / edit for both (v1.4.2): the peer deleted or edited
    // one of THEIR messages. Never a new bubble and never a
    // notification — apply it to the saved history in place and
    // update the inbox preview to the tombstone / new text.
    if (msg.kind == 'delete' || msg.kind == 'edit' || msg.kind == 'react') {
      unawaited(_applyRemoteDeleteEdit(msg, chatId, from));
      return;
    }
    // Group message: route to the group chat, prefixed by the sender.
    if (isGroupMsg) {
      final incoming = ChatScreen.messageFromLive(msg, chatId);
      // OFFLINE-FIRST (v1.1.35): save first, then download the
      // media at once — the file must be on the phone before the
      // user opens the chat (or goes offline). The upsert is
      // awaited first so the download's upsert can never be
      // overwritten by the bare one.
      unawaited(() async {
        await ChatStore.instance.upsert(chatId, incoming);
        if (await MediaDownloader.shouldAutoDownload()) {
          await MediaDownloader.downloadAndAttach(incoming);
        }
      }());
      if (_deletedGroupIds.contains(chatId)) {
        // Deleted group, new message: the user is still a member
        // (no leave-group endpoint), so the chat comes back
        // instead of piling up history nobody can see.
        final deleted = Set<String>.of(_deletedGroupIds)..remove(chatId);
        unawaited(
          SharedPreferences.getInstance().then(
            (prefs) =>
                prefs.setStringList('deleted_group_chats_v1', deleted.toList()),
          ),
        );
        if (mounted) setState(() => _deletedGroupIds = deleted);
        unawaited(_reloadFromStore());
        return;
      }
      _upsertGroup(
        msg.groupId!,
        '@$from: ${previewLabelFor(msg.text, msg.mediaKind)}',
        unread: chatIsOpen ? 0 : 1,
      );
      return;
    }
    if (store.isAccepted(from)) {
      // PERSIST (v1.1.14): the old code only updated the Home list
      // preview here and never saved the message anywhere, so
      // opening the chat later showed nothing — the message was
      // lost unless the user was inside that exact inbox when it
      // arrived. ChatScreen dedups by id, so saving here can never
      // double the bubble when the chat is open too.
      final incoming = ChatScreen.messageFromLive(msg, chatId);
      // OFFLINE-FIRST (v1.1.35): save first, then download the
      // media at once (see the group branch above).
      unawaited(() async {
        await ChatStore.instance.upsert(chatId, incoming);
        if (await MediaDownloader.shouldAutoDownload()) {
          await MediaDownloader.downloadAndAttach(incoming);
        }
      }());
      _upsertChat(
        from,
        previewLabelFor(msg.text, msg.mediaKind),
        unread: chatIsOpen ? 0 : 1,
      );
    } else {
      // PERSIST (v1.1.30): a message that arrives BEFORE the
      // request is accepted used to live only in the request
      // preview (FriendRequestStore.addIncoming, latest message
      // only) and was never saved — after accept, opening the
      // chat showed nothing. Save EVERY pre-accept message to
      // ChatStore exactly like the accepted path, so the history
      // is there when the chat opens after accept. The request
      // preview still updates to the latest message below, and
      // the accept/decline flow itself is untouched.
      final incoming = ChatScreen.messageFromLive(msg, chatId);
      // OFFLINE-FIRST (v1.1.35): save first, then download the
      // media at once (see the group branch above).
      unawaited(() async {
        await ChatStore.instance.upsert(chatId, incoming);
        if (await MediaDownloader.shouldAutoDownload()) {
          await MediaDownloader.downloadAndAttach(incoming);
        }
      }());
      store.addIncoming(from, msg.text, msg.time);
      if (mounted) setState(() {});
    }
  }

  /// Apply a peer's delete-for-both / edit to the saved history
  /// (v1.4.2): find the message by id, tombstone it ("@x deleted
  /// this message" — the inbox preview shows who deleted it) or
  /// swap in the new text, then persist + refresh the preview.
  Future<void> _applyRemoteDeleteEdit(
    LiveMessage msg,
    String chatId,
    String from,
  ) async {
    try {
      final payload = jsonDecode(msg.text) as Map<String, dynamic>;
      final targetId = payload['id'] as String?;
      if (targetId == null || targetId.isEmpty) return;
      final messages = await ChatStore.instance.load(chatId);
      final i = messages.indexWhere((m) => m.id == targetId);
      if (i < 0) return;
      final target = messages[i];
      if (msg.kind == 'react') {
        // One emoji per person (v1.4.5): empty emoji clears it.
        // No inbox preview change — reactions are not messages.
        final emoji = payload['emoji'] as String? ?? '';
        if (emoji.isEmpty) {
          target.reactions.remove(from);
        } else {
          target.reactions[from] = emoji;
        }
        await ChatStore.instance.save(chatId, messages);
        return;
      }
      if (msg.kind == 'delete') {
        target.text = '@$from deleted this message';
        target.deletedBy = from;
        target.reactions.clear();
        await ChatStore.instance.save(chatId, messages);
        _upsertChat(from, target.text);
      } else {
        final newText = payload['text'] as String?;
        if (newText == null) return;
        target.text = newText;
        target.edited = true;
        await ChatStore.instance.save(chatId, messages);
        _upsertChat(from, newText);
      }
    } catch (_) {}
  }

  /// Write the inbox preview (last message + unread) into the
  /// SQLite contacts table so it survives restart / offline /
  /// logout. v1.1.26: the old code only updated the in-memory list
  /// — after a restart _reloadFromStore rebuilt the preview from
  /// the placeholder, so a message that arrived while the app was
  /// closed never showed in the list.
  void _touchContact(
    String chatId,
    String text,
    DateTime time, {
    int unreadDelta = 0,
    String? username,
    String? name,
    String? kind,
    String? groupId,
    List<String>? members,
  }) {
    if (_owner.isEmpty) return;
    unawaited(
      LocalDb.instance.updateLastMessage(
        _owner,
        chatId,
        text: text,
        time: time,
        unreadDelta: unreadDelta,
        username: username,
        name: name,
        kind: kind,
        groupId: groupId,
        members: members,
      ),
    );
  }

  /// Smooth auto-follow (v1.1.35): the list is newest-first, so a
  /// new message lands at the top — glide there instead of jumping,
  /// but only when the user is already near the top; never yank a
  /// list someone scrolled down to read. Called after the live
  /// arrivals below (_upsertChat / _upsertGroup).
  void _followNewest() {
    if (!_listController.hasClients) return;
    if (_listController.offset > 240) return;
    _listController.animateTo(
      0,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  void _upsertChat(String username, String lastMessage, {int unread = 0}) {
    _touchContact(
      'live-$username',
      lastMessage,
      DateTime.now(),
      unreadDelta: unread,
      username: username,
    );
    if (!mounted) return;
    setState(() {
      final i = _chats.indexWhere((c) => c.username == username);
      if (i >= 0) {
        final c = _chats[i];
        _chats[i] = _withLast(c, lastMessage, DateTime.now())
          ..unread = c.unread + unread;
      } else {
        _chats.insert(0, _chatFor(username, lastMessage)..unread = unread);
      }
      // Newest first.
      _chats.sort((a, b) => b.time.compareTo(a.time));
    });
    _followNewest();
  }

  void _upsertGroup(String groupId, String lastMessage, {int unread = 1}) {
    _touchContact(
      'group-$groupId',
      lastMessage,
      DateTime.now(),
      unreadDelta: unread,
      kind: 'group',
      groupId: groupId,
    );
    if (!mounted) return;
    if (!_chats.any((c) => c.groupId == groupId)) {
      // (v1.8.9) A group message for a group with no row yet — a
      // member just added, or the list never refreshed — used to
      // vanish: the row only appeared on the next full reload.
      // Refresh from the server now, so the group appears at once
      // (the saved message becomes its preview there).
      unawaited(_loadGroupsInBackground());
      return;
    }
    setState(() {
      final i = _chats.indexWhere((c) => c.groupId == groupId);
      if (i >= 0) {
        final c = _chats[i];
        _chats[i] = _withLast(c, lastMessage, DateTime.now())
          ..unread = c.unread + unread;
        _chats.sort((a, b) => b.time.compareTo(a.time));
      }
    });
    _followNewest();
  }

  /// Long-press a chat: pin it to the top (or unpin it).
  Future<void> _togglePin(ChatItem chat) async {
    final prefs = await SharedPreferences.getInstance();
    final pinned = Set<String>.of(_pinnedIds);
    if (pinned.contains(chat.id)) {
      pinned.remove(chat.id);
    } else {
      pinned.add(chat.id);
    }
    await prefs.setStringList('pinned_chats_v1', pinned.toList());
    if (mounted) setState(() => _pinnedIds = pinned);
  }

  /// Archive: removes the chat from the main list; it stays under
  /// "Archived" and can be unarchived from there.
  Future<void> _toggleArchive(ChatItem chat) async {
    final prefs = await SharedPreferences.getInstance();
    final archived = Set<String>.of(_archivedIds);
    if (archived.contains(chat.id)) {
      archived.remove(chat.id);
    } else {
      archived.add(chat.id);
    }
    await prefs.setStringList('archived_chats_v1', archived.toList());
    if (mounted) setState(() => _archivedIds = archived);
  }

  /// Black Hole (v1.7.10): moves a chat into / out of the vault.
  /// The chat leaves the main list AND Archived, and only the
  /// Black Hole page (double-tap the eye, PIN gate) shows it
  /// again. Storage is the same `hidden_chats_v1` set as before
  /// — only the UI name changed from "Hide chat".
  Future<void> _toggleHidden(ChatItem chat) async {
    final prefs = await SharedPreferences.getInstance();
    final hidden = Set<String>.of(_hiddenIds);
    if (hidden.contains(chat.id)) {
      hidden.remove(chat.id);
    } else {
      hidden.add(chat.id);
    }
    await prefs.setStringList('hidden_chats_v1', hidden.toList());
    if (mounted) {
      setState(() => _hiddenIds = hidden);
    }
  }

  /// Eye triple-tap window (v1.9.0, window shortened to 200 ms
  /// in v2.0.4 — the 350 ms wait is what made the menu feel
  /// late): Flutter's built-in double-tap only waits ~300 ms
  /// between taps, and a normal "tap… tap" is slower than
  /// that — so taps are counted by hand. The window is 200 ms
  /// between taps: a deliberate fast triple-tap lands inside
  /// it, while the single-tap share menu now appears after
  /// only ~0.2 s. Three taps inside the window open Black
  /// Hole; one or two taps never do.
  DateTime? _eyeLastTap;
  int _eyeTapCount = 0;
  Timer? _eyeSingleTapTimer;

  /// Eye tap (v1.9.0, 200 ms window since v2.0.4): the third
  /// tap inside 200 ms opens Black Hole at once; otherwise the
  /// tap count opens the share menu when the window closes. A
  /// slow tap (gap over 200 ms) restarts the count, so slow
  /// taps can never open the vault.
  void _onEyeTap(BuildContext btnCtx) {
    final now = DateTime.now();
    if (_eyeLastTap != null &&
        now.difference(_eyeLastTap!).inMilliseconds < 200) {
      _eyeTapCount++;
    } else {
      _eyeTapCount = 1;
    }
    _eyeLastTap = now;
    _eyeSingleTapTimer?.cancel();
    if (_eyeTapCount >= 3) {
      _eyeTapCount = 0;
      _eyeLastTap = null;
      _openBlackHole();
      return;
    }
    _eyeSingleTapTimer = Timer(const Duration(milliseconds: 200), () {
      _eyeTapCount = 0;
      _eyeLastTap = null;
      if (mounted) _showShareMenu(btnCtx);
    });
  }

  /// Black Hole open (v1.8.1): the vault is an overlay INSIDE
  /// the Chats tab, not a pushed route — Home's Scaffold (and
  /// its bottom navbar) never goes away, so the app's own
  /// interface stays exactly as it is. The vault screen asks
  /// for its PIN every time — no remembered unlock.
  bool _blackHoleOpen = false;

  void _openBlackHole() {
    setState(() => _blackHoleOpen = true);
  }

  void _closeBlackHole() {
    // Guarded (v1.8.7): the navbar tap and the lifecycle
    // observer both call this — a setState when already closed
    // would rebuild the whole inbox for nothing.
    if (!_blackHoleOpen || !mounted) return;
    setState(() => _blackHoleOpen = false);
  }

  /// Close the vault if open (v1.8.7): Home's bottom navbar
  /// calls this when Chats is tapped. Closing IS locking — the
  /// vault screen is discarded, so the next open shows the PIN
  /// gate again (there is no remembered unlock).
  void closeBlackHole() => _closeBlackHole();

  /// Share menu (v1.7.10): the eye is a plain icon now (a
  /// PopupMenuButton would swallow the double-tap), so a single
  /// tap opens the same two items through showMenu, anchored
  /// under the button.
  Future<void> _showShareMenu(BuildContext btnCtx) async {
    final box = btnCtx.findRenderObject() as RenderBox?;
    final scheme = Theme.of(btnCtx).colorScheme;
    final position = box == null
        ? const RelativeRect.fromLTRB(100, 100, 100, 100)
        : RelativeRect.fromLTRB(
            box.localToGlobal(Offset.zero).dx,
            box.localToGlobal(Offset.zero).dy + box.size.height,
            MediaQuery.of(btnCtx).size.width -
                box.localToGlobal(Offset.zero).dx -
                box.size.width,
            0,
          );
    final value = await showMenu<String>(
      context: btnCtx,
      position: position,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      elevation: 8,
      color: scheme.surfaceContainerHigh,
      items: [
        _shareMenuItem(
          btnCtx,
          value: 'share-screen',
          icon: Icons.desktop_windows_rounded,
          label: 'Share screen',
        ),
        _shareMenuItem(
          btnCtx,
          value: 'share-camera',
          icon: Icons.videocam_rounded,
          label: 'Share camera',
        ),
      ],
    );
    if (value != null) _onInboxMenu(value);
  }

  /// Long-press chat menu (v1.6.1, restyled like the Forward
  /// sheet): rounded-top sheet + drag handle, each action a modern
  /// tile with a tinted rounded icon tile, rows staggering in with
  /// SlideFadeIn, Delete as the red danger row. What each action
  /// DOES is unchanged (pin / archive / hide / delete, same
  /// handlers as before).
  void _showChatMenu(ChatItem chat) {
    final pinned = _pinnedIds.contains(chat.id);
    final archived = _archivedIds.contains(chat.id);
    final hidden = _hiddenIds.contains(chat.id);
    final scheme = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            Responsive.wPct(ctx, 0.05),
            Responsive.hPct(ctx, 0.012),
            Responsive.wPct(ctx, 0.05),
            Responsive.hPct(ctx, 0.025),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: math.min(Responsive.wPct(ctx, 0.11), 40.0),
                height: math.max(Responsive.hPct(ctx, 0.006), 4.0),
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              SizedBox(height: Responsive.hPct(ctx, 0.018)),
              SlideFadeIn(
                delay: const Duration(milliseconds: 40),
                child: _newSheetTile(
                  ctx,
                  icon: pinned
                      ? Icons.push_pin_outlined
                      : Icons.push_pin_rounded,
                  title: pinned ? 'Unpin chat' : 'Pin chat',
                  subtitle: pinned
                      ? 'Remove this chat from Pinned'
                      : 'Keep this chat at the top',
                  onTap: () {
                    Navigator.pop(ctx);
                    _togglePin(chat);
                  },
                ),
              ),
              SizedBox(height: Responsive.hPct(ctx, 0.012)),
              SlideFadeIn(
                delay: const Duration(milliseconds: 80),
                child: _newSheetTile(
                  ctx,
                  icon: archived
                      ? Icons.unarchive_rounded
                      : Icons.archive_rounded,
                  title: archived ? 'Unarchive chat' : 'Archive chat',
                  subtitle: archived
                      ? 'Move this chat back to the list'
                      : 'Move this chat to Archived',
                  onTap: () {
                    Navigator.pop(ctx);
                    _toggleArchive(chat);
                  },
                ),
              ),
              SizedBox(height: Responsive.hPct(ctx, 0.012)),
              SlideFadeIn(
                delay: const Duration(milliseconds: 120),
                child: _newSheetTile(
                  ctx,
                  icon: hidden
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_rounded,
                  title: hidden
                      ? 'Remove from Black Hole'
                      : 'Add to Black Hole',
                  subtitle: hidden
                      ? 'Show this chat in the main list'
                      : 'Move this chat into the Black Hole vault',
                  onTap: () {
                    Navigator.pop(ctx);
                    _toggleHidden(chat);
                  },
                ),
              ),
              SizedBox(height: Responsive.hPct(ctx, 0.012)),
              SlideFadeIn(
                delay: const Duration(milliseconds: 160),
                child: _newSheetTile(
                  ctx,
                  icon: Icons.delete_outline_rounded,
                  title: 'Delete chat',
                  subtitle: 'Delete for me, or for everyone',
                  // v1.6.7: FULL dark-red card, white text + white
                  // icon — the same treatment as "Delete for
                  // everyone" in chat_screen.dart (was red text +
                  // red tile on a grey card).
                  fullDanger: true,
                  onTap: () {
                    Navigator.pop(ctx);
                    _confirmDeleteChat(chat);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Delete: ask HOW first, then wipe. Two choices for a 1-1
  /// chat (v1.6.7) — "Delete for me" (this phone only, the old
  /// behaviour) and "Delete for everyone" (both phones, see
  /// [_deleteChat]). Groups offer Delete for me only: there is
  /// no group-wide delete, and other members keep their
  /// messages — the dialog says so plainly.
  Future<void> _confirmDeleteChat(ChatItem chat) async {
    final canDeleteBoth = !chat.isGroup && chat.username.isNotEmpty;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Delete this chat?',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: math.min(Responsive.wPct(ctx, 0.05), 20.0),
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                chat.isGroup
                    ? 'Messages in this group will be deleted from this phone.\n\nGroups can only be deleted for you — other members keep their messages.'
                    : 'All messages in this chat will be deleted.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              if (canDeleteBoth)
                SlideFadeIn(
                  delay: const Duration(milliseconds: 40),
                  child: _newSheetTile(
                    ctx,
                    icon: Icons.delete_forever_rounded,
                    title: 'Delete for everyone',
                    subtitle:
                        'Removes this chat for you and for ${chat.username}.',
                    // FULL dark-red card, white text + white icon
                    // — same as "Delete for everyone" in
                    // chat_screen.dart.
                    fullDanger: true,
                    onTap: () => Navigator.pop(ctx, 'everyone'),
                  ),
                ),
              if (canDeleteBoth) const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 120),
                child: _newSheetTile(
                  ctx,
                  icon: Icons.delete_outline_rounded,
                  title: 'Delete for me',
                  subtitle: 'Removes this chat from this phone only.',
                  onTap: () => Navigator.pop(ctx, 'me'),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == 'everyone') {
      await _deleteChat(chat, forEveryone: true);
    } else if (choice == 'me') {
      await _deleteChat(chat);
    }
  }

  /// Delete a chat (v1.6.7): local wipe first, then — only for
  /// "Delete for everyone" — the peer is told with a 'delete'
  /// envelope carrying {"chat_delete": true}. It rides the normal
  /// relay (ChatService.send enqueues it in the outbox first, so
  /// deleting while offline still reaches the peer on reconnect;
  /// the server stores the envelope for an offline peer and
  /// delivers it on their next connect, exactly like a
  /// per-message delete-for-both — no server change needed). The
  /// peer's phone deletes the whole chat on receipt (see
  /// [_deleteChatById] + ChatScreen's listener). LIMIT: the peer
  /// must open the app to receive it — if they never open it,
  /// their copy stays. The send happens AFTER the local wipe so
  /// the outbox row is never cleared by it (ChatStore.clear
  /// deletes outbox rows for the chat).
  Future<void> _deleteChat(ChatItem chat, {bool forEveryone = false}) async {
    await _deleteChatLocal(chat);
    if (!forEveryone || chat.isGroup || chat.username.isEmpty) return;
    ChatService.instance.send(
      toUsername: chat.username,
      text: jsonEncode({'chat_delete': true}),
      kind: 'delete',
    );
    if (mounted) showInfoSnack(context, 'Deleted for everyone.');
  }

  /// A chat-delete envelope arrived from the peer (v1.6.7): they
  /// deleted this whole chat for everyone. Delete it locally
  /// exactly like my own Delete for me — and NEVER send a delete
  /// back, or the two phones would ping-pong deletes forever.
  /// The row may already be gone from the list; the history on
  /// disk is wiped either way.
  Future<void> _deleteChatById(String chatId, String username) async {
    final i = _chats.indexWhere((c) => c.id == chatId);
    if (i >= 0) {
      await _deleteChatLocal(_chats[i]);
    } else if (username.isNotEmpty) {
      await _deleteChatLocal(_chatFor(username, ''));
    } else {
      await ChatStore.instance.clear(chatId);
    }
  }

  /// Local wipe for one chat (was [_deleteChat] before v1.6.7):
  /// SQLite messages + outbox rows, the contacts row, pin /
  /// archive / hidden flags, the display-name override, and the
  /// FriendRequestStore contact (1-1) so the next reload does
  /// not rebuild the row — a later message from them arrives as
  /// a fresh friend request, not a chat. Groups are remembered
  /// in deleted_group_chats_v1 instead (no leave-group endpoint).
  Future<void> _deleteChatLocal(ChatItem chat) async {
    // 1. Local history: SQLite messages + queued outbox rows for
    // this chat (ChatStore.clear is the existing delete path).
    await ChatStore.instance.clear(chat.id);
    // 1b. The SQLite contacts row too, or the inbox rebuilds it.
    if (_owner.isNotEmpty) {
      await LocalDb.instance.deleteContact(_owner, chat.id);
    }
    final prefs = await SharedPreferences.getInstance();
    // 2. Drop pin / archive / hidden flags so nothing stale
    // survives for this chat id.
    final pinned = Set<String>.of(_pinnedIds)..remove(chat.id);
    final archived = Set<String>.of(_archivedIds)..remove(chat.id);
    final hidden = Set<String>.of(_hiddenIds)..remove(chat.id);
    await prefs.setStringList('pinned_chats_v1', pinned.toList());
    await prefs.setStringList('archived_chats_v1', archived.toList());
    await prefs.setStringList('hidden_chats_v1', hidden.toList());
    // 3. Display-name override for this contact, if any.
    if (chat.username.isNotEmpty) {
      await prefs.remove('${ChatScreen.displayNameKeyPrefix}${chat.username}');
    }
    // 4. Remove the row itself. 1-1: forget the contact in
    // FriendRequestStore, so the next reload does not rebuild the
    // row from the accepted list; a later message from them
    // arrives as a fresh friend request, not a chat. Group: there
    // is no leave-group endpoint and groups reload from the
    // server, so remember the delete locally instead — the row
    // stays gone until a new message in that group brings it back
    // (see _onIncoming).
    if (chat.isGroup) {
      final deleted = Set<String>.of(_deletedGroupIds)..add(chat.id);
      await prefs.setStringList('deleted_group_chats_v1', deleted.toList());
      if (mounted) setState(() => _deletedGroupIds = deleted);
    } else if (chat.username.isNotEmpty) {
      await FriendRequestStore.instance.removeContact(chat.username);
    }
    if (!mounted) return;
    setState(() {
      _pinnedIds = pinned;
      _archivedIds = archived;
      _hiddenIds = hidden;
      _displayNames.remove(chat.username);
      _chats.removeWhere((c) => c.id == chat.id);
    });
  }

  void _onSearchChanged(String v) {
    _searchTimer?.cancel();
    // v2.0.6: a pasted profile invite link (https /invite/<user>,
    // tabut://user/<user>, buraq://user/<user>) searches for that
    // username instead of failing validation.
    final linked = parseBuraqUserLink(v.trim());
    final raw = linked ?? v;
    // Local search (v1.4.17): updates at once, every keystroke,
    // even for short queries and display names — no 4-char floor
    // and no server round-trip before my own chats show.
    final q = raw.trim().toLowerCase().replaceFirst(RegExp(r'^@'), '');
    setState(() {
      _searchQuery = q;
      _found = null;
      _searchError = null;
      _searchBusy = false;
    });
    if (q.isEmpty) return;
    // Server check is Suggestions-only: it needs a full, valid
    // username. Anything shorter / invalid still searches my
    // chats locally above — it just gets no suggestion.
    if (validateUsername(q) != null) return;
    _searchTimer = Timer(
      const Duration(milliseconds: 600),
      () => _checkUser(q),
    );
  }

  /// Local match (v1.4.17): username or display name, prefix or
  /// substring, case-insensitive. Groups match on their name, or
  /// on a member's username.
  bool _chatMatches(ChatItem c, String q) {
    if (q.isEmpty) return true;
    if (c.name.toLowerCase().contains(q)) return true;
    if (c.username.toLowerCase().contains(q)) return true;
    if (c.isGroup) {
      return c.members.any((m) => m.toLowerCase().contains(q));
    }
    return false;
  }

  /// The server found a user who is NOT already in my chats — the
  /// only case that earns a Suggestions row. A match that is
  /// already a chat shows as its chat row above instead.
  bool get _showSuggestion {
    if (_found != true || _searchQuery.isEmpty) return false;
    return !_chats.any((c) => c.username.toLowerCase() == _searchQuery);
  }

  Future<void> _checkUser(String username) async {
    final uErr = validateUsername(username);
    setState(() {
      _found = null;
      _searchError = uErr;
      _searchBusy = uErr == null;
      _searchAvatarUrl = null;
      _searchAvatarPath = null;
    });
    if (uErr != null) return;
    try {
      final exists = await ApiClient().userExists(username);
      if (!mounted) return;
      setState(() => _found = exists);
      if (exists) {
        // Avatar for the search result (cached profile first).
        final url = _avatarUrlFor(username);
        if (url != null) {
          setState(() {
            _searchAvatarUrl = url;
            _searchAvatarPath = _avatarPathFor(username);
          });
          // Save the photo for offline use (no-op if already
          // saved fresh).
          unawaited(
            AvatarCache.instance.refresh(username, true).then((p) {
              if (mounted && p != null && p != _searchAvatarPath) {
                setState(() {
                  _avatarPaths[username] = p;
                  _searchAvatarPath = p;
                });
              }
            }),
          );
        } else {
          try {
            final data = await ApiClient().getProfile(username);
            final has = data['has_avatar'] as bool? ?? false;
            if (has && mounted) {
              setState(
                () => _searchAvatarUrl = ApiClient().avatarUrl(username),
              );
            }
            unawaited(
              LocalDb.instance.setProfile(
                CachedProfile(
                  username: username,
                  displayName: data['display_name'] as String?,
                  hasAvatar: has,
                ),
              ),
            );
            if (has) {
              unawaited(
                AvatarCache.instance.refresh(username, true).then((p) {
                  if (mounted && p != null) {
                    setState(() {
                      _avatarPaths[username] = p;
                      _searchAvatarPath = p;
                    });
                  }
                }),
              );
            }
          } catch (_) {}
        }
      }
    } on ApiException catch (e) {
      // OFFLINE (v1.1.26): a known contact is findable without the
      // server — the username works online AND offline. Only an
      // unknown username shows the no-connection error.
      final known = _chats.any((c) => c.username == username);
      if (mounted) {
        setState(() {
          if (known) {
            _found = true;
            _searchError = null;
            _searchAvatarUrl = _avatarUrlFor(username);
            // Offline search result shows the SAVED photo too.
            _searchAvatarPath = _avatarPathFor(username);
          } else {
            _searchError = e.kind == ApiErrorKind.network
                ? 'No connection — only people already in your inbox can be found offline.'
                : e.message;
          }
        });
      }
    } catch (_) {
      final known = _chats.any((c) => c.username == username);
      if (mounted) {
        setState(() {
          if (known) {
            _found = true;
            _searchError = null;
            _searchAvatarUrl = _avatarUrlFor(username);
            _searchAvatarPath = _avatarPathFor(username);
          } else {
            _searchError = 'Could not reach the server.';
          }
        });
      }
    } finally {
      if (mounted) setState(() => _searchBusy = false);
    }
  }

  /// Warm-resume reset (v1.6.7, HomeScreen): back to the plain
  /// Chats list — search cleared (and unfocused) + filter All.
  /// Called from Home's reset signal when the app comes back
  /// after being backgrounded. The vault closes too (v1.8.7):
  /// a resume must never land back inside the open vault —
  /// it locks, and the user sees Chats.
  void resetToInbox() {
    _closeBlackHole();
    _clearSearch();
    if (_filter != _InboxFilter.all) {
      setState(() => _filter = _InboxFilter.all);
    }
    // v2.5.8: every arrival glides to the top (newest chats +
    // typing dots) — the once-only first-launch glide above is
    // not enough for a resume or a tab tap.
    _scrollToTopForced();
  }

  void _clearSearch() {
    _searchTimer?.cancel();
    _searchCtrl.clear();
    // v1.6.7: leaving the search also drops its focus — this is
    // the return-from-chat path, where the popped chat's focused
    // message field used to hand focus to this field and pop the
    // keyboard up on the inbox without any tap.
    _searchFocus.unfocus();
    setState(() {
      _searchQuery = '';
      _found = null;
      _searchError = null;
      _searchBusy = false;
      _searchAvatarUrl = null;
      _searchAvatarPath = null;
    });
  }

  /// Black Hole (v2.7.2): a hidden chat never opens straight
  /// from Home — the PIN gate comes first. [skipHiddenGate] is
  /// ONLY for the vault itself (its onOpenChat): the vault is
  /// already unlocked, so asking again would double-prompt.
  Future<void> _openChat(ChatItem chat, {bool skipHiddenGate = false}) async {
    final opened = await openChatWithHiddenGate(
      context,
      chat,
      alreadyUnlocked: skipHiddenGate,
      open: (c) => _openChatNow(c),
    );
    if (!opened) return;
  }

  Future<void> _openChatNow(ChatItem chat) async {
    // Opening a chat marks it read in the SQLite inbox.
    if (_owner.isNotEmpty && chat.id != 'note-to-self') {
      unawaited(LocalDb.instance.markContactRead(_owner, chat.id));
      if (mounted) {
        setState(() {
          final i = _chats.indexWhere((c) => c.id == chat.id);
          if (i >= 0) _chats[i].unread = 0;
        });
      }
    }
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ChatScreen(chat: chat)),
    );
    // v1.4.42: mark read AGAIN on return — messages that arrived
    // while this chat was open were read here, so the badge must
    // be cleared before the reload below re-reads the contacts
    // table (an awaited mark, so the reload cannot race it and
    // resurrect a stale badge).
    if (_owner.isNotEmpty && chat.id != 'note-to-self') {
      await LocalDb.instance.markContactRead(_owner, chat.id);
      if (mounted) {
        setState(() {
          final i = _chats.indexWhere((c) => c.id == chat.id);
          if (i >= 0) _chats[i].unread = 0;
        });
      }
    }
    // Back on Home: the search bar is cleared (v1.1.35) — no
    // leftover query / result card / filter from the search that
    // opened this chat.
    _clearSearch();
    _reloadFromStore();
    // v1.6.7: a background update that finished while this chat
    // was open shows its completed dialog now that Home is on top.
    _maybeShowCompletedUpdate();
  }

  Future<void> _acceptRequest(String username) async {
    if (_accepting) return;
    _accepting = true;
    try {
      await FriendRequestStore.instance.accept(username);
      // Deterministic envelope id (v1.6.0, Bug 3): a re-sent
      // accept carries the same id, so the peer's upsert dedups
      // it instead of adding a second system row.
      ChatService.instance.sendSystem(
        toUsername: username,
        kind: 'accept',
        clientMsgId: 'accept-$username',
      );
      await _reloadFromStore();
      if (mounted) {
        _openChat(_chatFor(username, 'Tap to open chat'));
      }
    } finally {
      _accepting = false;
    }
  }

  Future<void> _declineRequest(String username) async {
    await FriendRequestStore.instance.decline(username);
    // v1.6.0 (Bug 1): tell the requester — the old decline was
    // local-only, so they waited on "Request sent" forever.
    // Queued in the outbox when offline, like 'accept'.
    ChatService.instance.sendSystem(
      toUsername: username,
      kind: 'decline',
      clientMsgId: 'decline-$username',
    );
    if (mounted) setState(() {});
  }

  /// Pen FAB: new chat or new group.
  /// Inbox 3-dot menu: link share needs NO chat — the link works
  /// for anyone who has it (CalNyx-style). Tapping goes DIRECTLY
  /// to the share screen (v1.1.14 — the middle "Share your screen"
  /// modal is deleted); the share screen itself shows the link to
  /// copy or send anywhere.
  void _onInboxMenu(String value) {
    switch (value) {
      case 'share-screen':
        Navigator.push(
          context,
          ShareScreen.route(
            chatName: 'Anyone with the link',
            kind: ShareKind.screen,
          ),
        );
      case 'share-camera':
        Navigator.push(
          context,
          ShareScreen.route(
            chatName: 'Anyone with the link',
            kind: ShareKind.camera,
          ),
        );
    }
  }

  /// One item of the redesigned inbox menu: a blue-tinted
  /// rounded-square icon tile + label, with comfortable padding.
  PopupMenuItem<String> _shareMenuItem(
    BuildContext ctx, {
    required String value,
    required IconData icon,
    required String label,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    return PopupMenuItem<String>(
      value: value,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: scheme.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, size: 20, color: scheme.onPrimaryContainer),
          ),
          const SizedBox(width: 14),
          Text(
            label,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }

  /// New chat / New group sheet (v1.4.5): rounded top, drag
  /// handle, two big modern tiles with tinted icon tiles and
  /// subtitles — each tile slides and fades in one after another.
  void _showNewSheet() {
    setState(() => _newSheetOpen = true);
    showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Drag handle.
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              SlideFadeIn(
                delay: const Duration(milliseconds: 40),
                child: _newSheetTile(
                  ctx,
                  icon: Icons.chat_bubble_rounded,
                  title: 'New chat',
                  subtitle: 'Start a 1-1 chat with anyone',
                  onTap: () {
                    Navigator.pop(ctx);
                    showInviteSheet(context);
                  },
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 80),
                child: _newSheetTile(
                  ctx,
                  icon: Icons.qr_code_scanner_rounded,
                  title: 'Scan QR',
                  subtitle: 'Scan a Tabut code to find someone',
                  onTap: () {
                    Navigator.pop(ctx);
                    Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const QrScanScreen()),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 120),
                child: _newSheetTile(
                  ctx,
                  icon: Icons.group_rounded,
                  title: 'New group',
                  subtitle: 'Create a group with your people',
                  onTap: () async {
                    Navigator.pop(ctx);
                    final created = await Navigator.push<Map<String, dynamic>>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const GroupCreateScreen(),
                      ),
                    );
                    if (created != null) _reloadFromStore();
                  },
                ),
              ),
            ],
          ),
        ),
      ),
      // Sheet closed (tap outside, drag down, Back, or a tile) —
      // the + rotates back (v1.4.10).
    ).whenComplete(() {
      if (mounted) setState(() => _newSheetOpen = false);
    });
  }

  /// One big tile in the New chat / New group sheet (and the
  /// long-press chat menu, v1.6.1): a tinted rounded icon tile,
  /// title + subtitle, chevron. % sizes — on a 360px phone the
  /// tile is ~48, icon 24, title 17, subtitle 14, as before.
  /// [titleColor]/[iconTileColor]/[iconColor] override the
  /// defaults for danger rows (Delete); unset = the normal blue
  /// tile + onSurface title.
  Widget _newSheetTile(
    BuildContext ctx, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? titleColor,
    Color? iconTileColor,
    Color? iconColor,
    // v1.6.7: full dark-red card — the whole tile is
    // AppColors.deleteRed with white text + white icon, the same
    // treatment as the "Delete for everyone" card in
    // chat_screen.dart _DeleteOptionsSheet. The old red icon on
    // a red tile was invisible (red on red).
    bool fullDanger = false,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    final tileSize = math.min(Responsive.wPct(ctx, 0.13), 52.0);
    final isFullDanger = fullDanger;
    return PressScale(
      child: Material(
        color: isFullDanger ? AppColors.deleteRed : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Responsive.wPct(ctx, 0.04),
              vertical: Responsive.hPct(ctx, 0.018),
            ),
            child: Row(
              children: [
                Container(
                  width: tileSize,
                  height: tileSize,
                  decoration: BoxDecoration(
                    color: isFullDanger
                        ? Colors.white.withValues(alpha: 0.22)
                        : (iconTileColor ?? scheme.primaryContainer),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    icon,
                    size: math.min(Responsive.wPct(ctx, 0.067), 26.0),
                    color: isFullDanger
                        ? Colors.white
                        : (iconColor ?? scheme.onPrimaryContainer),
                  ),
                ),
                SizedBox(width: Responsive.wPct(ctx, 0.035)),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: math.min(Responsive.wPct(ctx, 0.045), 17.0),
                          fontWeight: FontWeight.w600,
                          color: isFullDanger
                              ? Colors.white
                              : (titleColor ?? scheme.onSurface),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: math.min(Responsive.wPct(ctx, 0.036), 14.0),
                          color: isFullDanger
                              ? Colors.white.withValues(alpha: 0.85)
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: math.min(Responsive.wPct(ctx, 0.06), 24.0),
                  color: isFullDanger ? Colors.white : scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Black Hole overlay (v1.8.1): replaces the whole Chats tab
    // body — header, search, list — while Home's bottom navbar
    // stays put underneath. System back closes the vault instead
    // of leaving the app.
    if (_blackHoleOpen) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _closeBlackHole();
        },
        child: BlackHoleScreen(
          hiddenChats: _chats.where((c) => _hiddenIds.contains(c.id)).toList(),
          username: _owner,
          presence: _presence,
          presencePulse: _presencePulse,
          pinnedIds: _pinnedIds,
          onOpenChat: (chat) => _openChat(chat, skipHiddenGate: true),
          onShowMenu: _showChatMenu,
          onClose: _closeBlackHole,
        ),
      );
    }
    final requests = FriendRequestStore.instance.incomingList;
    final scheme = Theme.of(context).colorScheme;
    final visibleChats = _chats
        .where(
          (c) => !_archivedIds.contains(c.id) && !_hiddenIds.contains(c.id),
        )
        .toList();
    // Filter pills (v1.1.26, Request reworked v1.4.7): All =
    // everything except incoming requests; People = 1-1 chats
    // only (no groups) — INCLUDING requests I sent; Group =
    // groups only; Request = incoming requests ONLY (cards, not
    // rows — while a request is unaccepted it shows nowhere
    // else). Hidden chats are NOT a filter any more (v1.7.10) —
    // they live only in the Black Hole vault.
    final filteredChats = switch (_filter) {
      _InboxFilter.group => visibleChats.where((c) => c.isGroup).toList(),
      _InboxFilter.people => visibleChats.where((c) => !c.isGroup).toList(),
      _InboxFilter.request => <ChatItem>[],
      _InboxFilter.all => visibleChats,
    };
    final pinnedChats = filteredChats
        .where((c) => _pinnedIds.contains(c.id))
        .toList();
    final otherChats = filteredChats
        .where((c) => !_pinnedIds.contains(c.id))
        .toList();
    // Local-first search (v1.4.17): my chats on the current page
    // (pill filter already applied above) that match the query.
    // These come first, as normal chat rows; the server result
    // below is only a Suggestion, never mixed into this list.
    final isSearching = _searchQuery.isNotEmpty;
    final searchMatches = isSearching
        ? filteredChats.where((c) => _chatMatches(c, _searchQuery)).toList()
        : <ChatItem>[];
    final archivedChats = _filter == _InboxFilter.all
        ? _chats.where((c) => _archivedIds.contains(c.id)).toList()
        : <ChatItem>[];
    return Scaffold(
      floatingActionButton: FloatingActionButton(
        heroTag: 'new-chat',
        tooltip: 'New chat or group',
        shape: const CircleBorder(),
        // Dark blue bg (v1.4.10, same as the filter pills).
        backgroundColor: AppColors.ownBubble,
        foregroundColor: Colors.white,
        onPressed: _showNewSheet,
        // + icon (was the old pen/edit icon). Rotates 45° into an
        // × while the New sheet is open (v1.4.10 animation).
        child: AnimatedRotation(
          turns: _newSheetOpen ? 0.125 : 0,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeInOut,
          child: const Icon(Icons.add_rounded, size: 30),
        ),
      ),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: Column(
          children: [
            // Header: Signal-style — app name on its own line, then
            // the search field ALWAYS visible below it. No search
            // icon, no expanding bar, no blue outline, no '@'.
            SafeArea(
              bottom: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  Responsive.horizontalPadding(context),
                  Responsive.hPct(context, 0.008),
                  Responsive.horizontalPadding(context),
                  Responsive.hPct(context, 0.006),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Tabut',
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(
                                  fontWeight: FontWeight.bold,
                                  // v1.6.0: % size — ~6.5% of width
                                  // (23 on a 360px phone), capped so
                                  // a wide web window doesn't explode.
                                  fontSize: math.min(
                                    Responsive.wPct(context, 0.065),
                                    26.0,
                                  ),
                                  // A little letter spacing on the
                                  // wordmark (v1.4.8).
                                  letterSpacing: 2,
                                ),
                          ),
                        ),
                        // Inbox eye (v1.4.4: was a 3-dot menu) —
                        // Share lives here (CalNyx-style link
                        // share): anyone with the link can watch /
                        // listen, no chat needed. No "Join a share"
                        // item any more — the join tab already lives
                        // INSIDE Share screen and Share camera.
                        // v1.7.10: the eye is rotated 90° (its
                        // corners point up/down now, so it reads
                        // tall), and it is a plain icon — a
                        // PopupMenuButton would swallow the
                        // double-tap. Single tap = share menu,
                        // triple-tap = Black Hole (PIN gate).
                        // v1.9.0: the taps are counted by hand
                        // (_onEyeTap, 200 ms window since v2.0.4)
                        // — Flutter's built-in window (~300 ms)
                        // was too tight for a real tap… tap, and
                        // the old 350 ms wait made the menu feel
                        // late.
                        Builder(
                          builder: (btnCtx) => Tooltip(
                            message: 'Share',
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _onEyeTap(btnCtx),
                              child: const Padding(
                                padding: EdgeInsets.all(12),
                                child: RotatedBox(
                                  quarterTurns: 1,
                                  child: Icon(Icons.visibility_rounded),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: Responsive.hPct(context, 0.01)),
                    _signalSearchBar(scheme),
                    // Filter pills (v1.1.26): All / Group / Request,
                    // directly under the search bar.
                    SizedBox(height: Responsive.hPct(context, 0.01)),
                    _filterPills(scheme),
                  ],
                ),
              ),
            ),
            // Suggestions (v1.4.17): a user the server found who is
            // NOT already in my chats — a separate section below
            // the search bar, never mixed into my chat list. My
            // own matching chats are the list below, first.
            // (The old code showed this single card as the ONLY
            // search result and never filtered my chats at all.)
            if (_searchBusy)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else if (_showSuggestion)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 4),
                    child: Text(
                      'Suggestions',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Card(
                    margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: ListTile(
                      leading: UserAvatar(
                        name: _searchQuery,
                        color: Colors.teal,
                        imageUrl: _searchAvatarUrl,
                        imageFile: _searchAvatarPath != null
                            ? File(_searchAvatarPath!)
                            : null,
                      ),
                      title: Text('@$_searchQuery'),
                      subtitle: _displayNames[_searchQuery] != null
                          ? Text(_displayNames[_searchQuery]!)
                          : const Text('Tap to view profile'),
                      trailing: const Icon(Icons.person_add_rounded),
                      onTap: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                ProfileScreen(username: _searchQuery),
                          ),
                        );
                        _clearSearch();
                      },
                    ),
                  ),
                ],
              )
            else if (_searchError != null &&
                isSearching &&
                searchMatches.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _searchError!,
                  style: TextStyle(color: scheme.error, fontSize: 12),
                ),
              ),
            SizedBox(height: Responsive.hPct(context, 0.008)),
            // Current 1-1 call banner (v1.4.12): live elapsed time +
            // tap to return to the call. Leaving the app no longer
            // ends the call, so this is how the user gets back to it.
            ValueListenableBuilder<CallStatus>(
              valueListenable: CallService.instance.status,
              builder: (context, status, _) {
                if (status != CallStatus.calling &&
                    status != CallStatus.connected) {
                  return const SizedBox.shrink();
                }
                return ValueListenableBuilder<Duration>(
                  valueListenable: CallService.instance.elapsed,
                  builder: (context, elapsed, _) => CurrentCallBanner(
                    peerName: CallService.instance.peerDisplayName.isNotEmpty
                        ? CallService.instance.peerDisplayName
                        : CallService.instance.peerUsername,
                    elapsed: elapsed,
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const CallScreen()),
                    ),
                  ),
                );
              },
            ),
            // Incoming share invite banner (v1.4.12): the peer's
            // share used to be invisible — the invite notifier was
            // never read anywhere. Join opens the share screen in
            // Join mode; Dismiss clears it.
            ValueListenableBuilder<ShareInvite?>(
              valueListenable: ShareService.instance.incomingInvite,
              builder: (context, invite, _) {
                if (invite == null) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Card(
                    child: ListTile(
                      leading: Icon(switch (invite.kind) {
                        ShareKind.camera => Icons.videocam_rounded,
                        ShareKind.screen => Icons.desktop_windows_rounded,
                      }, color: scheme.primary),
                      title: Text(
                        '@${invite.hostUsername} is sharing '
                        '${switch (invite.kind) {
                          ShareKind.camera => 'their camera',
                          ShareKind.screen => 'their screen',
                        }}',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton(
                            onPressed: () {
                              ShareService.instance.incomingInvite.value = null;
                              Navigator.push(
                                context,
                                ShareScreen.route(
                                  chatName: invite.hostUsername,
                                  kind: invite.kind,
                                  peerUsername: invite.hostUsername,
                                  roomId: invite.roomId,
                                  hostUsername: invite.hostUsername,
                                  initialJoin: true,
                                ),
                              );
                            },
                            child: const Text('Join'),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 20),
                            tooltip: 'Dismiss',
                            onPressed: () {
                              ShareService.instance.incomingInvite.value = null;
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
            Expanded(
              // v1.4.35: NO AnimatedSwitcher here any more. It used
              // to fade the WHOLE list out and back in (250 ms)
              // whenever its child was treated as new — the inbox
              // visibly "disappeared and came back" on its own
              // (user's video). The list is a plain ListView now
              // with a stable key, so it stays on screen through
              // every reload; filter switches just rebuild it.
              // The Pinned/Note-to-self section is built in build()
              // from a getter, never from the reloaded list, so no
              // reload can ever drop it.
              child: ListView(
                controller: _listController,
                // Stable key (v1.4.5): only the filter is in the
                // key, so the list element — and its scroll
                // position — survives new messages, pins and
                // archives. The old key changed on every count
                // change, which rebuilt the list and reset the
                // scroll to the top each time. The filter still
                // changes the key, so switching pills keeps its
                // AnimatedSwitcher transition.
                key: ValueKey('list-${_filter.name}'),
                padding: const EdgeInsets.only(bottom: 16),
                children: [
                  // Requests (v1.4.7): incoming requests live ONLY
                  // under the Request filter — while unaccepted
                  // they show in neither All nor People. Accepting
                  // one removes the card and the chat moves into
                  // People + All (see _acceptRequest).
                  if (requests.isNotEmpty &&
                      _filter == _InboxFilter.request) ...[
                    const SectionTitle('Requests'),
                    ...requests.map(
                      (r) => AnimatedSize(
                        duration: const Duration(milliseconds: 250),
                        child: _requestCard(r, scheme),
                      ),
                    ),
                  ],
                  // Searching (v1.4.17): ONLY the matching chats
                  // from the current page, as normal chat rows.
                  // Nothing found = the filtered inbox, with a
                  // short empty state — never a blank page.
                  if (isSearching) ...[
                    if (searchMatches.isNotEmpty) ...[
                      const SectionTitle('Chats'),
                      ...searchMatches.map(_chatTile),
                    ] else
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text('No chats found for \'@$_searchQuery\'.'),
                      ),
                  ] else if (_filter == _InboxFilter.all) ...[
                    const SectionTitle('Pinned'),
                    _chatTile(_noteToSelf),
                    ...pinnedChats.map(_chatTile),
                    if (otherChats.isNotEmpty) ...[
                      const SectionTitle('Chats'),
                      ...otherChats.map(_chatTile),
                    ],
                  ] else if (_filter == _InboxFilter.group) ...[
                    if (pinnedChats.isNotEmpty || otherChats.isNotEmpty) ...[
                      const SectionTitle('Groups'),
                      ...pinnedChats.map(_chatTile),
                      ...otherChats.map(_chatTile),
                    ] else
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text('No groups yet — tap + to create one.'),
                      ),
                  ] else if (_filter == _InboxFilter.people) ...[
                    if (pinnedChats.isNotEmpty || otherChats.isNotEmpty) ...[
                      const SectionTitle('People'),
                      ...pinnedChats.map(_chatTile),
                      ...otherChats.map(_chatTile),
                    ] else
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text(
                          'No people yet — tap + to message someone.',
                        ),
                      ),
                  ] else ...[
                    // Request filter (v1.4.7): rows are empty by
                    // design — the incoming requests are the cards
                    // above. Only the empty state lives here.
                    if (requests.isEmpty)
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text('No requests.'),
                      ),
                  ],
                  // Archived: tap to expand, long-press one to unarchive.
                  // Hidden while searching — the search is over the
                  // current page's visible chats.
                  if (archivedChats.isNotEmpty && !isSearching) ...[
                    ListTile(
                      leading: const Icon(Icons.archive_rounded),
                      title: Text('Archived (${archivedChats.length})'),
                      trailing: Icon(
                        _showArchived
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                      ),
                      onTap: () =>
                          setState(() => _showArchived = !_showArchived),
                    ),
                    if (_showArchived) ...archivedChats.map(_chatTile),
                  ],
                  // No "No chats yet" state: Note to self is always
                  // here, so the list is never empty.
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// One incoming friend request, modern card (v1.4.2): avatar +
  /// name + first message on top, then a row of two pill buttons —
  /// Accept (filled, check icon) and Delete (soft red, trash icon).
  /// Only unaccepted requests ever reach this card: accepting
  /// removes it from the store, so it leaves Request and the chat
  /// appears under People + All instead (see _acceptRequest).
  Widget _requestCard(IncomingRequest r, ColorScheme scheme) {
    // v1.6.0: % sizes, same 16%-of-width avatar as the chat tiles,
    // capped so a wide web window doesn't explode.
    final avatarRadius = math.min(Responsive.wPct(context, 0.08), 34.0);
    final nameSize = math.min(Responsive.wPct(context, 0.045), 17.0);
    final subtitleSize = math.min(Responsive.wPct(context, 0.038), 15.0);
    final timeSize = math.min(Responsive.wPct(context, 0.032), 13.0);
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      elevation: 0,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                UserAvatar(
                  name: r.username,
                  color: Colors.teal,
                  radius: avatarRadius,
                  imageUrl: _avatarUrlFor(r.username),
                  imageFile: _avatarFileFor(r.username),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '@${r.username}',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: nameSize,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        r.text.isEmpty ? 'Wants to chat' : r.text,
                        style: TextStyle(
                          fontSize: subtitleSize,
                          color: scheme.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Text(
                  TimeFormat.timeLabel(r.time),
                  style: TextStyle(
                    fontSize: timeSize,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // v1.7.0: shared pills — Accept primary, Delete
            // danger, equal flex, ~2.2% gap. (Was errorContainer
            // light red; the pill's dark red matches Delete.)
            Row(
              children: [
                BuraqPillButton(
                  icon: Icons.check_rounded,
                  label: 'Accept',
                  onPressed: () => _acceptRequest(r.username),
                  variant: BuraqPillVariant.primary,
                  expanded: true,
                ),
                SizedBox(width: Responsive.wPct(context, 0.022)),
                BuraqPillButton(
                  icon: Icons.delete_rounded,
                  label: 'Delete',
                  onPressed: () => _declineRequest(r.username),
                  variant: BuraqPillVariant.danger,
                  expanded: true,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Filter pills under the search bar (v1.1.26, People added
  /// v1.4.2): All / People / Group / Request. Small pills;
  /// selected = filled primary, unselected = grey surface.
  /// Tapping one filters the list (see build()). Hidden was a
  /// pill here until v1.7.10 — now the vault is the eye.
  Widget _filterPills(ColorScheme scheme) {
    const labels = {
      _InboxFilter.all: 'All',
      _InboxFilter.people: 'People',
      _InboxFilter.group: 'Group',
      _InboxFilter.request: 'Request',
    };
    // Horizontally scrollable (v1.4.5): the pills no longer fit a
    // narrow phone in one row.
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final f in _InboxFilter.values) ...[
            if (f != _InboxFilter.all) const SizedBox(width: 8),
            _filterPill(scheme, f, labels[f]!),
          ],
        ],
      ),
    );
  }

  /// A pill tap switches the filter at once (v1.4.5).
  void _onFilterTap(_InboxFilter f) {
    setState(() => _filter = f);
  }

  /// Filter pill (v1.4.8): NO counts any more — the pills show
  /// just their name. The Request pill turns dark yellow while
  /// there is an incoming request, so a new request is visible
  /// at a glance (selected or not); otherwise the selected pill
  /// is the darker blue (v1.4.7).
  /// Short auto-delete text for a Home row tag (v2.0.6): same
  /// 1D / 1h / 1min / 30s as the chat header badge.
  String _disappearingShort(int s) {
    if (s >= 86400) return '${s ~/ 86400}D';
    if (s >= 3600) return '${s ~/ 3600}h';
    if (s >= 60) return '${s ~/ 60}min';
    return '${s}s';
  }

  Widget _filterPill(ColorScheme scheme, _InboxFilter f, String label) {
    final selected = _filter == f;
    final hasRequests =
        f == _InboxFilter.request &&
        FriendRequestStore.instance.incomingList.isNotEmpty;
    final filled = hasRequests || selected;
    final bg = hasRequests
        ? AppColors.requestAmber
        : selected
        ? AppColors.ownBubble
        // v2.0.6: an inactive pill is the NORMAL background — only
        // its BORDER carries the old button colour
        // (surfaceContainerHighest), and it is slightly smaller.
        : scheme.surface;
    return GestureDetector(
      onTap: () => _onFilterTap(f),
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        // v2.0.6: % padding, slightly smaller — 3.5% of width /
        // 1% of height (was 4% / 1.2%).
        padding: EdgeInsets.symmetric(
          horizontal: Responsive.wPct(context, 0.035),
          vertical: Responsive.hPct(context, 0.01),
        ),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(20),
          border: filled
              ? null
              : Border.all(color: scheme.surfaceContainerHighest),
        ),
        child: Text(
          label,
          style: TextStyle(
            // v2.0.6: % size — 3.6% of width (13 on a 360px
            // phone), capped at 14 (was 3.8% / 15).
            fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
            fontWeight: FontWeight.w600,
            color: filled ? Colors.white : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  /// Signal search, same to same: a full-width grey pill — light
  /// #F6F6F6, dark #2B2B2B — magnifier on the left, hint "Search",
  /// NO border, NO blue outline, NO '@' prefix. The X lives INSIDE
  /// the pill and only shows while there is text to clear. Typing
  /// searches usernames live, exactly as before.
  Widget _signalSearchBar(ColorScheme scheme) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // v1.6.0: % sizes — hint 4.5% of width (16 on a 360px phone,
    // capped at 17), search icon 5.5% (20 on a 360px phone, capped
    // at 24), vertical padding 1.8% of height.
    final hintSize = math.min(Responsive.wPct(context, 0.045), 17.0);
    final searchIconSize = math.min(Responsive.wPct(context, 0.055), 24.0);
    const radius = BorderRadius.all(Radius.circular(24));
    // v1.6.2: visible 1px outline — the borderless #F6F6F6 fill
    // on a white background was invisible.
    final enabledBorder = OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: scheme.outlineVariant),
    );
    final focusedBorder = OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: scheme.primary, width: 1.5),
    );
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _searchCtrl,
      builder: (context, value, _) {
        return TextField(
          controller: _searchCtrl,
          // v1.6.7: never take focus / keyboard until tapped.
          focusNode: _searchFocus,
          autofocus: false,
          onChanged: _onSearchChanged,
          onSubmitted: (v) => _checkUser(v.trim().toLowerCase()),
          decoration: InputDecoration(
            prefixIcon: Icon(
              Icons.search_rounded,
              size: searchIconSize,
              color: scheme.onSurfaceVariant,
            ),
            hintText: 'Search chats and usernames',
            hintStyle: TextStyle(
              color: isDark ? AppColors.hintDark : AppColors.hintLight,
              fontSize: hintSize,
            ),
            suffixIcon: value.text.isEmpty
                ? null
                : IconButton(
                    icon: Icon(
                      Icons.close_rounded,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                    tooltip: 'Clear search',
                    onPressed: _clearSearch,
                  ),
            filled: true,
            fillColor: isDark
                ? AppColors.surfaceDark
                : AppColors.surfaceLightLow,
            border: enabledBorder,
            enabledBorder: enabledBorder,
            focusedBorder: focusedBorder,
            isDense: true,
            contentPadding: EdgeInsets.symmetric(
              horizontal: 16,
              vertical: Responsive.hPct(context, 0.018),
            ),
          ),
        );
      },
    );
  }

  Widget _chatTile(ChatItem chat) {
    final scheme = Theme.of(context).colorScheme;
    // v1.6.0: BIG list — % sizes, capped so a wide web window
    // doesn't explode. On a 360px phone: avatar radius ~29
    // (diameter ~58, 16% of width), name 18, preview 15, time 12,
    // badge radius ~12, pin ~13, dot ~16.
    final avatarRadius = math.min(Responsive.wPct(context, 0.08), 34.0);
    final nameSize = math.min(Responsive.wPct(context, 0.05), 20.0);
    final previewSize = math.min(Responsive.wPct(context, 0.042), 17.0);
    final timeSize = math.min(Responsive.wPct(context, 0.033), 13.0);
    final badgeRadius = math.min(Responsive.wPct(context, 0.032), 14.0);
    final badgeFontSize = math.min(Responsive.wPct(context, 0.032), 13.0);
    final pinSize = math.min(Responsive.wPct(context, 0.035), 16.0);
    final dotSize = math.min(Responsive.wPct(context, 0.045), 18.0);
    final time = chat.id == 'note-to-self'
        ? null
        : TimeFormat.timeLabel(chat.time);
    final pinned = _pinnedIds.contains(chat.id);
    // Typing in the list (v1.1.26): the tile subtitle becomes
    // "typing…" in the primary colour while the other side types.
    // For groups, any member typing shows "@username typing…".
    String? typingLabel;
    if (chat.isGroup) {
      for (final m in chat.members) {
        if (_typing.containsKey(m)) {
          typingLabel = '@$m typing…';
          break;
        }
      }
    } else if (_typing.containsKey(chat.username)) {
      typingLabel = 'typing…';
    }
    return ListTile(
      // v1.6.0: roomier rows — vertical 1.2% of height, horizontal
      // 4% of width.
      contentPadding: EdgeInsets.symmetric(
        vertical: Responsive.hPct(context, 0.012),
        horizontal: Responsive.wPct(context, 0.04),
      ),
      leading: chat.isGroup
          // Group photo (v1.8.9): one GroupAvatar widget — the
          // server photo when the group has one, else the same
          // teal + group icon the inbox header and the group
          // profile show. The old teal CircleAvatar here was one
          // of the three different renderings.
          ? GroupAvatar(
              imageUrl: chat.avatarUrl,
              radius: avatarRadius,
              avatarKey: chat.groupId,
            )
          // v1.1.26: the photo URL finally reaches the inbox tile —
          // the old code never passed imageUrl here, so only the
          // initial letter ever showed. v1.1.27: the SAVED file
          // wins over the URL, so the photo shows offline too.
          // v1.5.9: the same green presence dot as the chat
          // header, on the DP's bottom-right corner — live from
          // the _presence map (green = online, grey = offline).
          // v1.6.0: groups and Note to self (no username) get no
          // dot, but pending requests DO — their dot was missing
          // because PresenceAvatar used to bail out on isRequest.
          : PresenceAvatar(
              chat: chat,
              online: _presence[chat.username] ?? chat.online,
              pulse: _presencePulse,
              radius: avatarRadius,
              dotSize: dotSize,
            ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              chat.name,
              // v1.4.42: name is bold in the raw/main colour.
              // v1.6.0: % size — 5% of width (18 on a 360px
              // phone), capped at 20.
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: scheme.onSurface,
                fontSize: nameSize,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          ValueListenableBuilder<Map<String, int>>(
            valueListenable: DisappearingTimers.notifier,
            builder: (context, timers, _) {
              final secs = timers[chat.id] ?? 0;
              if (secs <= 0) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.timer_rounded,
                        size: 10,
                        color: scheme.onPrimaryContainer,
                      ),
                      const SizedBox(width: 2),
                      Text(
                        _disappearingShort(secs),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: scheme.onPrimaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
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
      subtitle: typingLabel != null
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    // The animated dots (below) carry the "…", so
                    // the label itself is just the words.
                    typingLabel.replaceAll('…', ''),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.primary,
                      fontWeight: FontWeight.w600,
                      fontSize: previewSize,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                _TypingDots(color: scheme.primary),
              ],
            )
          // (v1.8.5) A request I sent shows a small clock before
          // its preview, so "waiting for a reply" reads at a
          // glance in the list. Same style as the plain preview
          // otherwise — theme colour, % size, one line.
          : chat.isRequest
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
              // v1.4.42: a READ preview is grey; only an UNREAD
              // preview is strong (main colour, semibold). The old
              // code styled the preview exactly like the name.
              // v1.6.0: % size — 4.2% of width (15 on a 360px
              // phone), capped at 17.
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
          if (time != null)
            Text(
              time,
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
      onTap: () => _openChat(chat),
      // Long-press: pin / unpin.
      onLongPress: chat.id == 'note-to-self' ? null : () => _showChatMenu(chat),
    );
  }
}

/// The Story tab icon, drawn from the user's exact SVG (svgrepo
/// "Cards" by jaynewey, charm-icons, MIT — viewBox 0 0 16 16): a
/// card rect plus the second card peeking out on the right as an
/// open polyline. Drawn with CustomPaint like _MessengerIcon
/// below — flutter_svg is not in the pub cache, so no plugin.
/// Stroke-only (no fill), round caps and joins, stroke width 1.5
/// in SVG units, tinted with [color]: the nav's active colour when
/// selected, inactive colour when not.
class _StoryCardsIcon extends StatelessWidget {
  const _StoryCardsIcon({super.key, required this.color});
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 24,
      height: 24,
      child: CustomPaint(painter: _StoryCardsPainter(color)),
    );
  }
}

class _StoryCardsPainter extends CustomPainter {
  _StoryCardsPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    // The SVG is drawn in a 16x16 box; scale it to the widget size.
    final scale = size.width / 16;
    canvas.save();
    canvas.scale(scale, scale);
    // Front card.
    canvas.drawRect(const Rect.fromLTWH(1.75, 2.75, 8.25, 11.5), paint);
    // Second card peeking out on the right (open polyline, no fill).
    canvas.drawPath(
      Path()
        ..moveTo(10, 3.75)
        ..lineTo(14.25, 5.75)
        ..lineTo(10, 13.25),
      paint,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _StoryCardsPainter old) => old.color != color;
}

/// Messenger bubble icon, drawn from the user's exact SVG
/// (viewBox 0 0 50 50): a speech bubble with the tail at the
/// bottom-left. Flutter has no Messenger logo icon and no stock
/// bubble has this tail, so the SVG path data is drawn with
/// CustomPaint — no plugin, no asset file.
/// * selected: the outer path filled solid (the blue bubble from
///   the user's first screenshot).
/// * unselected: outer + inner paths with even-odd fill, which
///   renders as the outline bubble from the user's SVG.
class _MessengerIcon extends StatelessWidget {
  const _MessengerIcon({super.key, required this.color, required this.filled});
  final Color color;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 26,
      height: 26,
      child: CustomPaint(painter: _MessengerBubblePainter(color, filled)),
    );
  }
}

class _MessengerBubblePainter extends CustomPainter {
  _MessengerBubblePainter(this.color, this.filled);
  final Color color;
  final bool filled;

  /// Outer bubble (solid shape, tail at bottom-left) — the first
  /// subpath of the user's SVG.
  static final Path _outer = Path()
    ..moveTo(25, 4.0625)
    ..cubicTo(12.414063, 4.0625, 2.0625, 12.925781, 2.0625, 24)
    ..cubicTo(2.0625, 30.425781, 5.625, 36.09375, 11, 39.71875)
    ..cubicTo(10.992188, 39.933594, 11, 40.265625, 10.71875, 41.3125)
    ..cubicTo(10.371094, 42.605469, 9.683594, 44.4375, 8.25, 46.46875)
    ..lineTo(7.21875, 47.90625)
    ..lineTo(9, 47.9375)
    ..cubicTo(15.175781, 47.964844, 18.753906, 43.90625, 19.3125, 43.25)
    ..cubicTo(21.136719, 43.65625, 23.035156, 43.9375, 25, 43.9375)
    ..cubicTo(37.582031, 43.9375, 47.9375, 35.074219, 47.9375, 24)
    ..cubicTo(47.9375, 12.925781, 37.582031, 4.0625, 25, 4.0625)
    ..close();

  /// Outline bubble: outer + inner subpaths with even-odd fill —
  /// the full path of the user's SVG.
  static final Path _outline = Path()
    ..fillType = PathFillType.evenOdd
    ..addPath(_outer, Offset.zero)
    ..moveTo(25, 5.9375)
    ..cubicTo(36.714844, 5.9375, 46.0625, 14.089844, 46.0625, 24)
    ..cubicTo(46.0625, 33.910156, 36.714844, 42.0625, 25, 42.0625)
    ..cubicTo(22.996094, 42.0625, 21.050781, 41.820313, 19.21875, 41.375)
    ..lineTo(18.65625, 41.25)
    ..lineTo(18.28125, 41.71875)
    ..cubicTo(18.28125, 41.71875, 15.390625, 44.976563, 10.78125, 45.75)
    ..cubicTo(11.613281, 44.257813, 12.246094, 42.871094, 12.53125, 41.8125)
    ..cubicTo(12.929688, 40.332031, 12.9375, 39.3125, 12.9375, 39.3125)
    ..lineTo(12.9375, 38.8125)
    ..lineTo(12.5, 38.53125)
    ..cubicTo(7.273438, 35.21875, 3.9375, 29.941406, 3.9375, 24)
    ..cubicTo(3.9375, 14.089844, 13.28125, 5.9375, 25, 5.9375)
    ..close();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    // The SVG is drawn in a 50x50 box; scale it to the widget size.
    final scale = size.width / 50;
    canvas.save();
    canvas.scale(scale, scale);
    canvas.drawPath(filled ? _outer : _outline, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _MessengerBubblePainter old) =>
      old.color != color || old.filled != filled;
}

/// Animated typing dots (v1.1.35): three dots that fade in and out
/// one after another, shown after "typing" / "@user typing" in the
/// inbox tile subtitle. Loops while mounted; cheap (one controller,
/// three opacity tweens) and stops with the tile.
class _TypingDots extends StatefulWidget {
  const _TypingDots({required this.color});

  final Color color;

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Widget _dot(double begin, double end) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (_, __) {
        final t = _controller.value;
        // Staggered fade: each dot peaks 0.2 of the cycle after
        // the previous one, so the wave runs left to right.
        final phase = ((t - begin) / (end - begin)).clamp(0.0, 1.0);
        final opacity =
            0.25 + 0.75 * (phase < 0.5 ? phase * 2 : (1 - phase) * 2);
        return Opacity(
          opacity: opacity,
          child: Container(
            width: 4,
            height: 4,
            decoration: BoxDecoration(
              color: widget.color,
              shape: BoxShape.circle,
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _dot(0.0, 0.6),
        const SizedBox(width: 2),
        _dot(0.2, 0.8),
        const SizedBox(width: 2),
        _dot(0.4, 1.0),
      ],
    );
  }
}
