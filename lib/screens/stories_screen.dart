import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/black_hole_service.dart';
import '../services/chat_service.dart';
import '../services/local_db.dart';
import '../theme/app_theme.dart';
import '../services/auth_service.dart';
import '../services/friend_requests.dart';
import '../services/media_convert.dart';
import '../services/story_service.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'black_hole_screen.dart';
import 'chat_screen.dart';
import 'media_gallery_panel.dart';

enum StoryKind { photo, video, text }

// Friends-only (v1.9.10): there is no Public audience any more —
// a story goes to Friends (default) or Specific contacts only.
// The old `public` value was removed from the enum on purpose, so
// no code path can default to or send `visibility=public` again;
// local entries stored as 'public' before the change read back
// as Friends (see StoryEntry.fromJson).
enum StoryVisibility { friends, specific }

/// Default audience per story kind (v2.0.5, user request):
/// Text / Photo / Video each remember their own Friends-or-
/// Specific-contacts setting, saved in SharedPreferences, so
/// posting a story never asks "Who can see it?" again — Add to
/// story uses the saved default for that kind straight away.
/// The settings gear on the Story page edits these three.
/// Nothing here is per-post: changing a default only affects
/// stories posted after the change, never old ones.
class StoryDefaults {
  StoryDefaults._();

  static String _visKey(StoryKind k) => 'story_default_visibility_${k.name}';
  static String _specKey(StoryKind k) => 'story_default_specific_${k.name}';

  static Future<({StoryVisibility visibility, List<String> visibleTo})> load(
    StoryKind kind,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final vis = prefs.getString(_visKey(kind));
    final visibility = vis == 'specific'
        ? StoryVisibility.specific
        : StoryVisibility.friends;
    final specific = prefs.getStringList(_specKey(kind)) ?? <String>[];
    // A saved Specific with nobody in it is not a usable
    // default — treat it as Friends, so posting never silently
    // goes to nobody.
    if (visibility == StoryVisibility.specific && specific.isEmpty) {
      return (visibility: StoryVisibility.friends, visibleTo: <String>[]);
    }
    return (visibility: visibility, visibleTo: specific);
  }

  static Future<void> save(
    StoryKind kind,
    StoryVisibility visibility,
    List<String> visibleTo,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_visKey(kind), visibility.name);
    await prefs.setStringList(
      _specKey(kind),
      visibility == StoryVisibility.specific ? visibleTo : <String>[],
    );
  }

  /// Short audience line for the settings sheet, e.g. "Friends"
  /// or "Specific contacts (3)".
  static String label(StoryVisibility v, List<String> visibleTo) =>
      v == StoryVisibility.specific
      ? 'Specific contacts (${visibleTo.length})'
      : 'Friends';
}

/// Stories: server-backed first, local-only fallback.
///
/// The server (src/stories.rs) owns the truth: POST /stories,
/// GET /stories/feed, POST /stories/:id/view, GET /stories/:id/viewers.
/// It enforces the 24h expiry (feed excludes expired, the janitor
/// deletes them) and the audience — Friends = the accepted-chat
/// snapshot sent at post time (the server has no friend graph;
/// friend requests are local-only, so this phone expands Friends
/// to its accepted list when posting), Specific = exactly the
/// usernames chosen (any count). Public stories do not exist any
/// more (friends-only): the server rejects `visibility=public`
/// on create, never lists a public story to anyone but its
/// author, and a boot purge deletes the ones posted before the
/// change. Only the selected audience can fetch or view a story.
///
/// Until the server is redeployed with the stories routes, every
/// server call throws (404) and new stories are saved locally only
/// (the old `stories_v1` behaviour) with an honest snack — nothing
/// is shown as server-shared when it is not.
class StoryEntry {
  StoryEntry({
    required this.id,
    required this.filePath,
    required this.createdAt,
    this.kind = StoryKind.photo,
    this.text = '',
    this.visibility = StoryVisibility.friends,
    this.visibleTo = const [],
  });
  final String id;
  final String filePath; // empty for text stories
  final DateTime createdAt;
  final StoryKind kind;
  final String text; // text stories only
  final StoryVisibility visibility;
  final List<String> visibleTo; // specific contacts only

  DateTime get expiresAt => createdAt.add(const Duration(hours: 24));

  bool get isExpired => DateTime.now().isAfter(expiresAt);

  String get timeLeft {
    final left = expiresAt.difference(DateTime.now());
    if (left.isNegative) return 'Expired';
    if (left.inHours >= 1) return '${left.inHours}h left';
    return '${left.inMinutes}m left';
  }

  String get visibilityLabel {
    switch (visibility) {
      case StoryVisibility.friends:
        return 'Friends';
      case StoryVisibility.specific:
        return 'Specific contacts';
    }
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'filePath': filePath,
    'createdAt': createdAt.toIso8601String(),
    'kind': kind.name,
    'text': text,
    'visibility': visibility.name,
    'visibleTo': visibleTo,
  };

  factory StoryEntry.fromJson(Map<String, dynamic> j) => StoryEntry(
    id: j['id'] as String? ?? '',
    filePath: j['filePath'] as String? ?? '',
    createdAt:
        DateTime.tryParse(j['createdAt'] as String? ?? '') ?? DateTime.now(),
    kind: StoryKind.values.firstWhere(
      (k) => k.name == (j['kind'] as String? ?? 'photo'),
      orElse: () => StoryKind.photo,
    ),
    text: j['text'] as String? ?? '',
    visibility: StoryVisibility.values.firstWhere(
      // Local entries stored as 'public' before the friends-only
      // change read back as Friends — there is no Public any more.
      (v) => v.name == (j['visibility'] as String? ?? 'friends'),
      orElse: () => StoryVisibility.friends,
    ),
    visibleTo: (j['visibleTo'] as List? ?? [])
        .map((e) => e.toString())
        .toList(),
  );
}

/// One author in the feed, with their (unexpired, visible-to-me)
/// stories newest-first. The Story tab shows one card per author;
/// tapping it watches that author's stories in order.
class _FeedAuthor {
  _FeedAuthor({
    required this.username,
    required this.displayName,
    required this.hasAvatar,
    required this.stories,
  });
  final String username;
  final String displayName;
  final bool hasAvatar;
  final List<ServerStory> stories; // newest first
}

/// Shared feed loading (one copy for StoryRow and StoryTabScreen):
/// groups server stories by author, feed order, newest first in
/// each group. On success the feed is persisted for offline starts
/// and its media is prefetched in the background (v2.7.1, both
/// fire-and-forget — neither blocks the feed itself). When the
/// server is unreachable the last fetched feed is used instead,
/// so the stories tab still lists stories offline and tapping one
/// plays from the on-disk cache. Returns an empty list when the
/// server is unreachable and nothing was ever cached.
Future<List<_FeedAuthor>> fetchFeedAuthors(String token) async {
  List<ServerStory> feed;
  try {
    feed = await StoryService().fetchFeed(token);
    // v2.7.1: persist for offline starts + prefetch media in the
    // background. Both fire-and-forget — neither blocks the feed.
    unawaited(StoryService.saveFeedCache(feed));
    unawaited(StoryService.prefetchStories(token, feed));
  } catch (_) {
    // Server unreachable: last fetched feed (v2.7.1) — the tab
    // still lists stories and tapping one plays from cache.
    feed = await StoryService.loadFeedCache();
  }
  final grouped = <String, _FeedAuthor>{};
  final order = <String>[];
  for (final s in feed) {
    final a = grouped[s.authorUsername];
    if (a == null) {
      grouped[s.authorUsername] = _FeedAuthor(
        username: s.authorUsername,
        displayName: s.authorDisplayName,
        hasAvatar: s.authorHasAvatar,
        stories: [s],
      );
      order.add(s.authorUsername);
    } else {
      a.stories.add(s);
    }
  }
  return order.map((u) => grouped[u]!).toList();
}

/// Shared local-story loading: reads `stories_v1`, drops expired
/// stories (deleting their files) and saves the pruned list back.
Future<List<StoryEntry>> loadLocalStories() async {
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs.getString(_StoryRowState._key);
  var list = <StoryEntry>[];
  if (raw != null && raw.isNotEmpty) {
    try {
      list = (jsonDecode(raw) as List)
          .map((e) => StoryEntry.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {}
  }
  final alive = <StoryEntry>[];
  for (final s in list) {
    if (s.isExpired) {
      try {
        if (s.filePath.isNotEmpty) await File(s.filePath).delete();
      } catch (_) {}
    } else {
      alive.add(s);
    }
  }
  await prefs.setString(
    _StoryRowState._key,
    jsonEncode(alive.map((s) => s.toJson()).toList()),
  );
  return alive;
}

/// Add-a-story flow, shared by StoryRow and StoryTabScreen (one
/// copy): pick type -> pick visibility -> (specific contacts) ->
/// create on the server first, local-only fallback when unreachable.
/// Calls [onChanged] after any successful post so the caller reloads.
class StoryComposer {
  StoryComposer._();

  static String? get _token => AuthService.instance.token;

  /// Add-a-story sheet (v1.6.6): rebuilt in the New chat sheet's
  /// visual language (home_screen _showNewSheet) — rounded top,
  /// drag handle, big cards with a blue-tinted icon square, title
  /// + subtitle and chevron, tiles sliding/fading in one after
  /// another. Behaviour unchanged: pick a type, then visibility,
  /// then (for Specific) contacts, then post.
  static Future<void> showAddSheet(
    BuildContext context, {
    required VoidCallback onChanged,
  }) async {
    final choice = await showModalBottomSheet<_AddChoice>(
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
                child: _addSheetTile(
                  ctx,
                  icon: Icons.text_fields_rounded,
                  title: 'Text story',
                  subtitle: 'Share words with your friends',
                  onTap: () => Navigator.pop(ctx, _AddChoice.text),
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 80),
                child: _addSheetTile(
                  ctx,
                  icon: Icons.photo_rounded,
                  title: 'Photo story',
                  subtitle: 'Pick a photo from your gallery',
                  onTap: () => Navigator.pop(ctx, _AddChoice.photo),
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 120),
                child: _addSheetTile(
                  ctx,
                  icon: Icons.videocam_rounded,
                  title: 'Video story',
                  subtitle: 'Pick a video from your gallery',
                  onTap: () => Navigator.pop(ctx, _AddChoice.video),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    // v2.0.5: the saved default for this kind is the audience —
    // no "Who can see it?" sheet on every post any more. Only
    // when there is no usable default (Specific saved with nobody
    // in it — load() already normalises that to Friends, so this
    // is just the belt-and-braces path) ask the old way.
    final kind = switch (choice) {
      _AddChoice.text => StoryKind.text,
      _AddChoice.photo => StoryKind.photo,
      _AddChoice.video => StoryKind.video,
    };
    final def = await StoryDefaults.load(kind);
    if (!context.mounted) return;
    var visibility = def.visibility;
    var visibleTo = def.visibleTo;
    if (visibility == StoryVisibility.specific && visibleTo.isEmpty) {
      final pickedVisibility = await _pickVisibility(context);
      if (pickedVisibility == null || !context.mounted) return;
      visibility = pickedVisibility;
      visibleTo = [];
      if (visibility == StoryVisibility.specific) {
        final picked = await _pickSpecificContacts(context);
        if (picked == null || !context.mounted) return;
        if (picked.isEmpty) {
          showInfoSnack(context, 'No contacts chosen — story not added.');
          return;
        }
        visibleTo = picked;
      }
    }
    switch (choice) {
      case _AddChoice.text:
        await _addTextStory(context, visibility, visibleTo, onChanged);
      case _AddChoice.photo:
        await _addMediaStory(
          context,
          StoryKind.photo,
          visibility,
          visibleTo,
          onChanged,
        );
      case _AddChoice.video:
        await _addMediaStory(
          context,
          StoryKind.video,
          visibility,
          visibleTo,
          onChanged,
        );
    }
  }

  /// One big tile in the add-a-story sheet — the same tile as the
  /// New chat sheet (home_screen _newSheetTile): tinted rounded
  /// icon tile, title + subtitle, chevron. % sizes with the same
  /// caps, so it matches on small and large phones alike.
  static Widget _addSheetTile(
    BuildContext ctx, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    final tileSize = math.min(Responsive.wPct(ctx, 0.13), 52.0);
    return PressScale(
      child: Material(
        color: scheme.surfaceContainerHigh,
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
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    icon,
                    size: math.min(Responsive.wPct(ctx, 0.067), 26.0),
                    color: scheme.onPrimaryContainer,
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
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: math.min(Responsive.wPct(ctx, 0.036), 14.0),
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: math.min(Responsive.wPct(ctx, 0.06), 24.0),
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static Future<StoryVisibility?> _pickVisibility(
    BuildContext context, {
    StoryVisibility initial = StoryVisibility.friends,
  }) {
    // (v1.6.17) Bottom sheet in the New chat sheet's language —
    // was a centred SimpleDialog with bare text rows (the plain
    // grey box in the user's screenshot). Same return contract
    // (the chosen visibility, null = dismissed): the tap marks
    // the card selected first, so the blue check is visible,
    // then closes with the value.
    //
    // Friends-only (v1.9.10): no Public tile any more. Friends
    // is pre-selected (the default) — the user can still switch
    // to Specific before the sheet closes, so `choose` guards
    // the delayed pop with `popping`, not with `selected`.
    StoryVisibility selected = initial;
    bool popping = false;
    return showModalBottomSheet<StoryVisibility>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          void choose(StoryVisibility v) {
            setSheetState(() => selected = v);
            if (popping) return;
            popping = true;
            Future.delayed(const Duration(milliseconds: 150), () {
              if (ctx.mounted) Navigator.pop(ctx, selected);
            });
          }

          final scheme = Theme.of(ctx).colorScheme;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Drag handle.
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: scheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Who can see it?',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Choose who can watch this story.',
                    style: TextStyle(
                      fontSize: 14,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  SlideFadeIn(
                    delay: const Duration(milliseconds: 40),
                    child: _visibilityTile(
                      ctx,
                      icon: Icons.people_rounded,
                      title: 'Friends',
                      subtitle: 'Only your friends can see it',
                      selected: selected == StoryVisibility.friends,
                      onTap: () => choose(StoryVisibility.friends),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SlideFadeIn(
                    delay: const Duration(milliseconds: 80),
                    child: _visibilityTile(
                      ctx,
                      icon: Icons.how_to_reg_rounded,
                      title: 'Specific contacts',
                      subtitle: 'Only the contacts you choose',
                      selected: selected == StoryVisibility.specific,
                      onTap: () => choose(StoryVisibility.specific),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// One option card in the visibility sheet — the New chat sheet
  /// tile with a selected state: filled card + blue circle with a
  /// white check, so the chosen audience is unmistakable.
  static Widget _visibilityTile(
    BuildContext ctx, {
    required IconData icon,
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    final tileSize = math.min(Responsive.wPct(ctx, 0.13), 52.0);
    return PressScale(
      child: Material(
        color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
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
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    icon,
                    size: math.min(Responsive.wPct(ctx, 0.067), 26.0),
                    color: scheme.onPrimaryContainer,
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
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: math.min(Responsive.wPct(ctx, 0.036), 14.0),
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (selected)
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.check_rounded,
                      size: 18,
                      color: scheme.onPrimary,
                    ),
                  )
                else
                  Icon(
                    Icons.chevron_right_rounded,
                    size: math.min(Responsive.wPct(ctx, 0.06), 24.0),
                    color: scheme.onSurfaceVariant,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Pick specific contacts by username (checked live, like groups).
  static Future<List<String>?> _pickSpecificContacts(
    BuildContext context, {
    List<String> initial = const [],
  }) async {
    final ctrl = TextEditingController();
    final chosen = List<String>.of(initial);
    // (v1.6.17) Bottom sheet in the New chat sheet's language —
    // was a centred AlertDialog. Same return contract (the chosen
    // usernames, null = Cancel) and same live existence check;
    // isScrollControlled + viewInsets padding keep the field and
    // Done visible above the keyboard.
    final result = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final scheme = Theme.of(ctx).colorScheme;
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                12,
                20,
                24 + MediaQuery.of(ctx).viewInsets.bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Drag handle.
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: scheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Specific contacts',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Only these contacts will see your story.',
                    style: TextStyle(
                      fontSize: 14,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: ctrl,
                          decoration: const InputDecoration(
                            hintText: 'Username',
                            prefixText: '@',
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.add_rounded),
                        onPressed: () async {
                          final u = ctrl.text.trim().toLowerCase();
                          if (u.isEmpty || chosen.contains(u)) return;
                          var exists = false;
                          try {
                            exists = await ApiClient().userExists(u);
                          } catch (_) {}
                          if (!exists) {
                            if (context.mounted) {
                              showInfoSnack(context, 'No user named @$u.');
                            }
                            return;
                          }
                          setSheetState(() {
                            chosen.add(u);
                            ctrl.clear();
                          });
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (chosen.isNotEmpty)
                    Wrap(
                      spacing: 8,
                      children: chosen
                          .map(
                            (u) => Chip(
                              label: Text('@$u'),
                              onDeleted: () =>
                                  setSheetState(() => chosen.remove(u)),
                            ),
                          )
                          .toList(),
                    ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 8),
                      // v1.7.0: shared pill — primary, expanded.
                      BuraqPillButton(
                        label: 'Done',
                        onPressed: () => Navigator.pop(ctx, chosen),
                        variant: BuraqPillVariant.primary,
                        expanded: true,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    ctrl.dispose();
    return result;
  }

  /// Story settings (v2.0.5): the gear on the Story page.
  /// One row per kind — Text / Photo / Video — each showing its
  /// saved audience. Tap a row to change that kind's default:
  /// Friends, or Specific contacts (pick the people once, here).
  /// Add to story then posts with that default and never asks
  /// again. The sheet stays open after an edit, showing the new
  /// audience, so all three kinds can be set in one visit.
  static Future<void> showSettingsSheet(BuildContext context) async {
    final defaults =
        <StoryKind, ({StoryVisibility visibility, List<String> visibleTo})>{};
    for (final k in StoryKind.values) {
      defaults[k] = await StoryDefaults.load(k);
    }
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final scheme = Theme.of(ctx).colorScheme;
          Widget row(StoryKind kind, IconData icon, String title) {
            final d = defaults[kind]!;
            return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _addSheetTile(
                ctx,
                icon: icon,
                title: title,
                subtitle:
                    'Who can see it: ${StoryDefaults.label(d.visibility, d.visibleTo)}',
                onTap: () async {
                  final changed = await _editDefault(ctx, kind, d);
                  if (!changed || !ctx.mounted) return;
                  final fresh = await StoryDefaults.load(kind);
                  setSheetState(() => defaults[kind] = fresh);
                },
              ),
            );
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: scheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Story settings',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Set who can see each kind of story once — Add to story will use this and stop asking every time.',
                    style: TextStyle(
                      fontSize: 14,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  row(StoryKind.text, Icons.text_fields_rounded, 'Text story'),
                  row(StoryKind.photo, Icons.photo_rounded, 'Photo story'),
                  row(StoryKind.video, Icons.videocam_rounded, 'Video story'),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Edit one kind's default audience. Returns true when it was
  /// saved. Specific with nobody chosen is not saved (the old
  /// default stays) — a story must never silently go to nobody.
  static Future<bool> _editDefault(
    BuildContext context,
    StoryKind kind,
    ({StoryVisibility visibility, List<String> visibleTo}) current,
  ) async {
    final visibility = await _pickVisibility(
      context,
      initial: current.visibility,
    );
    if (visibility == null || !context.mounted) return false;
    var visibleTo = <String>[];
    if (visibility == StoryVisibility.specific) {
      final picked = await _pickSpecificContacts(
        context,
        initial: current.visibility == StoryVisibility.specific
            ? current.visibleTo
            : const [],
      );
      if (picked == null || !context.mounted) return false;
      if (picked.isEmpty) {
        showInfoSnack(context, 'No contacts chosen — not saved.');
        return false;
      }
      visibleTo = picked;
    }
    await StoryDefaults.save(kind, visibility, visibleTo);
    return true;
  }

  static Future<void> _addTextStory(
    BuildContext context,
    StoryVisibility visibility,
    List<String> visibleTo,
    VoidCallback onChanged,
  ) async {
    final ctrl = TextEditingController();
    final text = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _TextStorySheet(controller: ctrl),
    );
    if (text == null || text.isEmpty || !context.mounted) return;
    // Server first; local-only fallback when it is unreachable.
    final token = _token;
    if (token != null) {
      try {
        final audience = await _audienceFor(visibility, visibleTo);
        await StoryService().createStory(
          token: token,
          kind: 'text',
          text: text,
          visibility: _serverVisibility(visibility),
          visibleTo: audience,
        );
        onChanged();
        return;
      } catch (_) {}
    }
    final entry = StoryEntry(
      id: 's${DateTime.now().millisecondsSinceEpoch}',
      filePath: '',
      createdAt: DateTime.now(),
      kind: StoryKind.text,
      text: text,
      visibility: visibility,
      visibleTo: visibleTo,
    );
    await _saveLocalStory(entry);
    onChanged();
    if (context.mounted) {
      showInfoSnack(
        context,
        'Server unreachable — story saved on this phone only.',
      );
    }
  }

  /// Add a photo/video story (v1.6.7): the pick step is the SAME
  /// gallery as the inbox (MediaGalleryPanel, single-pick) —
  /// albums, newest-first grid, permission handling, no system
  /// picker. The old ImagePicker system picker is gone: one
  /// shared component, so one edit fixes both places. There was
  /// never a camera option here to keep (both tiles were
  /// gallery). Everything after the pick — convert, upload,
  /// local-only fallback — is unchanged.
  static Future<void> _addMediaStory(
    BuildContext context,
    StoryKind kind,
    StoryVisibility visibility,
    List<String> visibleTo,
    VoidCallback onChanged,
  ) async {
    final entity = await showModalBottomSheet<AssetEntity>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.75,
        child: MediaGalleryPanel(
          type: kind == StoryKind.video ? RequestType.video : RequestType.image,
          singleSelect: true,
          onPickSingle: (e) => Navigator.pop(ctx, e),
        ),
      ),
    );
    if (entity == null || !context.mounted) return;
    final pickedFile = await entity.loadFile();
    if (pickedFile == null || !context.mounted) return;
    final pickedPath = pickedFile.path;
    // v1.6.4: convert BEFORE upload — photo -> WebP, video ->
    // MP4 (H.264 + AAC) — and keep the converted file for the
    // local-only fallback too, so an offline story is small as
    // well. Conversion never blocks the post: on failure the
    // original file is used.
    final mediaKind = kind == StoryKind.video ? 'video' : 'image';
    var storyPath = pickedPath;
    var bytes = await File(pickedPath).readAsBytes();
    // v2.0.6: story-sized upload (1280px/q70 photo, 720p
    // video) — the full chat-sized file never finished
    // downloading on slow mobile data.
    final converted = await MediaConvert.convertStoryMediaFile(
      File(pickedPath),
      mediaKind,
    );
    if (converted != null) {
      storyPath = converted.path;
      bytes = await converted.readAsBytes();
    }
    // Server first: chunked upload, then the story claims it.
    final token = _token;
    if (token != null) {
      try {
        final uploaded = await ApiClient().uploadMedia(
          token: token,
          kind: mediaKind,
          bytes: bytes,
        );
        final audience = await _audienceFor(visibility, visibleTo);
        final posted = await StoryService().createStory(
          token: token,
          kind: _serverKind(kind),
          visibility: _serverVisibility(visibility),
          visibleTo: audience,
          mediaId: uploaded.$1,
        );
        // v2.7.1: the uploaded bytes already sit in a local file —
        // seed the cache with them so this story opens instantly
        // from the local file instead of re-downloading its own
        // upload.
        await StoryService.seedCachedMedia(posted, File(storyPath));
        onChanged();
        return;
      } catch (_) {}
    }
    // Local-only fallback (old behaviour).
    try {
      final dir = await getApplicationDocumentsDirectory();
      final storiesDir = Directory('${dir.path}/stories');
      await storiesDir.create(recursive: true);
      final ext = storyPath.split('.').last;
      final path =
          '${storiesDir.path}/story_${DateTime.now().millisecondsSinceEpoch}.$ext';
      await File(storyPath).copy(path);
      final entry = StoryEntry(
        id: 's${DateTime.now().millisecondsSinceEpoch}',
        filePath: path,
        createdAt: DateTime.now(),
        kind: kind,
        visibility: visibility,
        visibleTo: visibleTo,
      );
      await _saveLocalStory(entry);
      onChanged();
      if (context.mounted) {
        showInfoSnack(
          context,
          'Server unreachable — story saved on this phone only.',
        );
      }
    } catch (_) {
      if (context.mounted) {
        showInfoSnack(context, 'Could not add story.');
      }
    }
  }

  static Future<void> _saveLocalStory(StoryEntry entry) async {
    final current = await loadLocalStories();
    final updated = [entry, ...current];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _StoryRowState._key,
      jsonEncode(updated.map((s) => s.toJson()).toList()),
    );
  }

  /// Audience list the server enforces for this post. Friends =
  /// my accepted chats right now (snapshot); Specific = the chosen
  /// usernames. There is no Public any more (friends-only).
  static Future<List<String>> _audienceFor(
    StoryVisibility visibility,
    List<String> specific,
  ) async {
    if (visibility == StoryVisibility.specific) return specific;
    if (visibility == StoryVisibility.friends) {
      await FriendRequestStore.instance.load();
      return FriendRequestStore.instance.accepted.toList();
    }
    return [];
  }

  static String _serverVisibility(StoryVisibility v) => switch (v) {
    StoryVisibility.friends => 'friends',
    StoryVisibility.specific => 'specific',
  };

  static String _serverKind(StoryKind k) => switch (k) {
    StoryKind.photo => 'photo',
    StoryKind.video => 'video',
    StoryKind.text => 'text',
  };
}

/// Legacy bubble row — no longer shown anywhere since v1.1.17
/// (stories live on the Story tab). Kept for now; its feed and
/// add logic now live in the shared helpers / StoryComposer above.
class StoryRow extends StatefulWidget {
  const StoryRow({super.key});

  @override
  State<StoryRow> createState() => _StoryRowState();
}

class _StoryRowState extends State<StoryRow> {
  static const _key = 'stories_v1';
  static const _viewedKey = 'stories_viewed_v1';
  List<StoryEntry> _stories = [];
  List<_FeedAuthor> _authors = [];
  Set<String> _viewed = {};
  bool _hasAvatar = false;

  String get _me => AuthService.instance.username ?? '';
  String? get _token => AuthService.instance.token;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _viewed = (prefs.getStringList(_viewedKey) ?? []).toSet();
    final alive = await loadLocalStories();
    if (mounted) setState(() => _stories = alive);
    if (_me.isNotEmpty) {
      try {
        final profile = await ApiClient().getProfile(_me);
        if (mounted) {
          setState(() => _hasAvatar = profile['has_avatar'] as bool? ?? false);
        }
      } catch (_) {}
    }
    await _loadFeed();
  }

  /// Server feed: groups stories by author, newest story first in
  /// each group, authors in feed order. Silent when offline or when
  /// the server has no stories routes yet — local stories still show.
  Future<void> _loadFeed() async {
    final token = _token;
    if (token == null || token.isEmpty) return;
    try {
      final authors = await fetchFeedAuthors(token);
      if (mounted) setState(() => _authors = authors);
    } catch (_) {
      // Server unreachable / routes not deployed yet: local stories
      // are the fallback; posting says so honestly at post time.
    }
  }

  Future<void> _save(List<StoryEntry> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(list.map((s) => s.toJson()).toList()),
    );
  }

  Future<void> _markViewed(String id) async {
    if (_viewed.contains(id)) return;
    _viewed.add(id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_viewedKey, _viewed.toList());
    if (mounted) setState(() {});
  }

  Future<void> _deleteLocalStory(StoryEntry s) async {
    try {
      if (s.filePath.isNotEmpty) await File(s.filePath).delete();
    } catch (_) {}
    final updated = _stories.where((e) => e.id != s.id).toList();
    setState(() => _stories = updated);
    await _save(updated);
  }

  Future<void> _deleteServerStory(ServerStory s) async {
    final token = _token;
    if (token == null) return;
    try {
      await StoryService().deleteStory(token, s.id);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not delete the story on the server.');
      }
      return;
    }
    await _loadFeed();
  }

  void _openViewer(StoryEntry s) {
    _markViewed(s.id);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _StoryViewer(
          entries: _stories,
          initialIndex: _stories.indexWhere((e) => e.id == s.id),
          onDelete: _deleteLocalStory,
        ),
      ),
    );
  }

  void _openAuthorViewer(_FeedAuthor author) {
    for (final s in author.stories) {
      _markViewed(s.id);
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _ServerStoryViewer(
          author: author,
          isMine: author.username == _me,
          onDelete: _deleteServerStory,
          onChanged: _loadFeed,
        ),
      ),
    );
  }

  /// Add-story sheet — the shared composer does the work (see
  /// StoryComposer); this just reloads the row afterwards.
  Future<void> _showAddSheet() =>
      StoryComposer.showAddSheet(context, onChanged: _load);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = Responsive.wPct(context, 0.16).clamp(56.0, 68.0).toDouble();
    // Bubbles: Add, then one per server author, then local-only
    // stories (kept while the server is unreachable / not deployed).
    final itemCount = 1 + _authors.length + _stories.length;
    return SizedBox(
      height: size + 24,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(
          horizontal: Responsive.horizontalPadding(context),
        ),
        separatorBuilder: (_, __) =>
            SizedBox(width: Responsive.wPct(context, 0.03)),
        itemCount: itemCount,
        itemBuilder: (context, i) {
          if (i == 0) return _addBubble(size, scheme);
          final a = i - 1;
          if (a < _authors.length)
            return _authorBubble(_authors[a], size, scheme);
          return _storyBubble(_stories[a - _authors.length], size, scheme);
        },
      ),
    );
  }

  /// First bubble, always there: my photo with a ring and a + badge.
  Widget _addBubble(double size, ColorScheme scheme) {
    return _bubbleColumn(
      size: size,
      label: 'Add to story',
      onTap: _showAddSheet,
      ringColor: scheme.outlineVariant,
      child: Stack(
        alignment: Alignment.bottomRight,
        children: [
          UserAvatar(
            name: _me,
            color: scheme.primary,
            radius: size / 2,
            imageUrl: _hasAvatar ? ApiClient().avatarUrl(_me) : null,
          ),
          Container(
            decoration: BoxDecoration(
              color: scheme.primary,
              shape: BoxShape.circle,
              border: Border.all(color: scheme.surface, width: 2),
            ),
            padding: const EdgeInsets.all(3),
            child: Icon(Icons.add_rounded, size: 14, color: scheme.onPrimary),
          ),
        ],
      ),
    );
  }

  /// One author with live stories: their newest story as the thumb
  /// (photo bytes fetched with the token, or an icon for text/video),
  /// display name underneath. Unviewed = primary ring, all viewed =
  /// grey ring. My own bubble says "You".
  Widget _authorBubble(_FeedAuthor author, double size, ColorScheme scheme) {
    final newest = author.stories.first;
    final allViewed = author.stories.every(
      (s) => s.viewedByMe || _viewed.contains(s.id),
    );
    final ring = allViewed ? scheme.outlineVariant : scheme.primary;
    final label = author.username == _me
        ? 'You'
        : (author.displayName.isEmpty ? author.username : author.displayName);
    Widget thumb;
    switch (newest.kind) {
      case 'photo':
        thumb = _ServerPhotoThumb(story: newest, size: size - 6);
      case 'video':
        thumb = Container(
          width: size - 6,
          height: size - 6,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: scheme.surfaceContainerHighest,
          ),
          child: Icon(
            Icons.play_circle_filled_rounded,
            size: size * 0.45,
            color: scheme.primary,
          ),
        );
      default:
        thumb = Container(
          width: size - 6,
          height: size - 6,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              colors: [AppColors.ownBubble, AppColors.storyGradientTeal],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: const Icon(Icons.text_fields_rounded, color: Colors.white),
        );
    }
    return _bubbleColumn(
      size: size,
      label: label,
      onTap: () => _openAuthorViewer(author),
      ringColor: ring,
      child: thumb,
    );
  }

  /// One posted LOCAL story: thumbnail inside a coloured ring. Tap
  /// the ring to watch it.
  Widget _storyBubble(StoryEntry s, double size, ColorScheme scheme) {
    final viewed = _viewed.contains(s.id);
    final ring = viewed ? scheme.outlineVariant : scheme.primary;
    Widget thumb;
    switch (s.kind) {
      case StoryKind.photo:
        thumb = ClipOval(
          child: Image.file(
            File(s.filePath),
            width: size - 6,
            height: size - 6,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => _thumbFallback(size, scheme),
          ),
        );
      case StoryKind.video:
        thumb = Container(
          width: size - 6,
          height: size - 6,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: scheme.surfaceContainerHighest,
          ),
          child: Icon(
            Icons.play_circle_filled_rounded,
            size: size * 0.45,
            color: scheme.primary,
          ),
        );
      case StoryKind.text:
        thumb = Container(
          width: size - 6,
          height: size - 6,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              colors: [AppColors.ownBubble, AppColors.storyGradientTeal],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: const Icon(Icons.text_fields_rounded, color: Colors.white),
        );
    }
    return _bubbleColumn(
      size: size,
      label: s.timeLeft,
      onTap: () => _openViewer(s),
      ringColor: ring,
      child: thumb,
    );
  }

  Widget _thumbFallback(double size, ColorScheme scheme) => Container(
    width: size - 6,
    height: size - 6,
    color: scheme.surfaceContainerHighest,
    child: const Icon(Icons.broken_image_rounded),
  );

  Widget _bubbleColumn({
    required double size,
    required String label,
    required VoidCallback onTap,
    required Color ringColor,
    required Widget child,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: ringColor, width: 3),
            ),
            padding: const EdgeInsets.all(3),
            child: child,
          ),
          const SizedBox(height: 4),
          SizedBox(
            width: size + 8,
            child: Text(
              label,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}

/// Rectangular photo thumb for a server story in the Story tab grid:
/// fetches the bytes once with the Bearer token (Image.network
/// cannot send auth headers). Fills its parent, cover fit.
class _ServerPhotoCardThumb extends StatefulWidget {
  const _ServerPhotoCardThumb({required this.story});
  final ServerStory story;

  @override
  State<_ServerPhotoCardThumb> createState() => _ServerPhotoCardThumbState();
}

class _ServerPhotoCardThumbState extends State<_ServerPhotoCardThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    final token = AuthService.instance.token;
    if (token != null) {
      // v2.0.8: thumb first (server 1.1.3, ~20-40 KB) — the grid
      // used to download the whole photo per card. No thumb yet
      // (old server / old story) falls back to the full bytes.
      StoryService()
          .storyThumbBytes(token, widget.story)
          .then((b) {
            if (mounted) setState(() => _bytes = b);
          })
          .catchError((_) {
            StoryService()
                .storyMediaBytes(token, widget.story)
                .then((b) {
                  if (mounted) setState(() => _bytes = b);
                })
                .catchError((_) {});
          });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_bytes == null) {
      return Container(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: const Center(child: Icon(Icons.photo_rounded)),
      );
    }
    // v2.0.4: decode at grid size, not full resolution — the full
    // bytes are only needed by the viewer.
    return Image.memory(
      _bytes!,
      fit: BoxFit.cover,
      cacheWidth: Responsive.wPct(context, 1.0).toInt(),
    );
  }
}

/// The Story tab: everyone's stories as cards in a 2-column grid.
/// First card is always "Add to story" (same composer as the old
/// bubble row). Tapping a card opens the existing full-screen
/// server/local viewer for that author's stories, with the view
/// count visible. Pull to refresh.
class StoryTabScreen extends StatefulWidget {
  const StoryTabScreen({super.key});

  @override
  State<StoryTabScreen> createState() => _StoryTabScreenState();
}

class _StoryTabScreenState extends State<StoryTabScreen> {
  List<_FeedAuthor> _authors = [];
  List<StoryEntry> _localStories = [];
  Set<String> _viewed = {};
  bool _hasAvatar = false;
  bool _loading = true;
  bool _feedFailed = false;

  String get _me => AuthService.instance.username ?? '';
  String? get _token => AuthService.instance.token;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _viewed = (prefs.getStringList(_StoryRowState._viewedKey) ?? []).toSet();
    final local = await loadLocalStories();
    var authors = <_FeedAuthor>[];
    var failed = false;
    final token = _token;
    if (token == null || token.isEmpty) {
      failed = true;
    } else {
      try {
        authors = await fetchFeedAuthors(token);
      } catch (_) {
        failed = true;
      }
    }
    var hasAvatar = false;
    if (_me.isNotEmpty) {
      try {
        final profile = await ApiClient().getProfile(_me);
        hasAvatar = profile['has_avatar'] as bool? ?? false;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _authors = authors;
      _localStories = local;
      _hasAvatar = hasAvatar;
      _feedFailed = failed;
      _loading = false;
    });
  }

  Future<void> _markViewed(String id) async {
    if (_viewed.contains(id)) return;
    _viewed.add(id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_StoryRowState._viewedKey, _viewed.toList());
    if (mounted) setState(() {});
  }

  void _openAuthorViewer(_FeedAuthor author) {
    for (final s in author.stories) {
      _markViewed(s.id);
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _ServerStoryViewer(
          author: author,
          isMine: author.username == _me,
          onDelete: _deleteServerStory,
          onChanged: _load,
        ),
      ),
    );
  }

  void _openLocalViewer(StoryEntry s) {
    _markViewed(s.id);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _StoryViewer(
          entries: _localStories,
          initialIndex: _localStories.indexWhere((e) => e.id == s.id),
          onDelete: _deleteLocalStory,
        ),
      ),
    );
  }

  Future<void> _deleteLocalStory(StoryEntry s) async {
    try {
      if (s.filePath.isNotEmpty) await File(s.filePath).delete();
    } catch (_) {}
    final current = await loadLocalStories();
    final updated = current.where((e) => e.id != s.id).toList();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _StoryRowState._key,
      jsonEncode(updated.map((e) => e.toJson()).toList()),
    );
    await _load();
  }

  Future<void> _deleteServerStory(ServerStory s) async {
    final token = _token;
    if (token == null) return;
    try {
      await StoryService().deleteStory(token, s.id);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not delete the story on the server.');
      }
      return;
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // Two tabs: Story keeps its stories grid; Buddies lists
    // accepted friends with an online dot, tap opens the inbox.
    // The Story content itself is untouched — it moved into
    // _storyBody below so the TabBarView can hold both tabs.
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Story'),
          // v2.5.8: 3-dot icon at the right of the title — same
          // Story settings sheet, only the icon changed (the
          // gear is gone; the action is identical).
          actions: [
            IconButton(
              icon: const Icon(Icons.more_vert_rounded),
              tooltip: 'Story settings',
              onPressed: () => StoryComposer.showSettingsSheet(context),
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Story'),
              Tab(text: 'Buddies'),
            ],
          ),
        ),
        body: TabBarView(children: [_storyBody(scheme), const _BuddiesTab()]),
      ),
    );
  }

  /// The Story tab's own content, unchanged: loading spinner,
  /// empty state, or the 2-column story grid.
  Widget _storyBody(ColorScheme scheme) {
    return _loading
        ? const Center(child: CircularProgressIndicator())
        : RefreshIndicator(
            onRefresh: _load,
            child: _authors.isEmpty && _localStories.isEmpty
                ? ListView(
                    padding: const EdgeInsets.all(24),
                    children: [
                      const SizedBox(height: 64),
                      Icon(
                        Icons.auto_stories_outlined,
                        size: 64,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'No stories yet',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _feedFailed
                            ? 'No stories to show right now — and the server could not be reached. Tap Add to story to post the first one.'
                            : 'Tap Add to story to post the first one.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 24),
                      Center(
                        // v1.7.0: shared pill — primary.
                        child: BuraqPillButton(
                          icon: Icons.add_rounded,
                          label: 'Add to story',
                          onPressed: () => StoryComposer.showAddSheet(
                            context,
                            onChanged: _load,
                          ),
                          variant: BuraqPillVariant.primary,
                        ),
                      ),
                    ],
                  )
                : CustomScrollView(
                    slivers: [
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                        sliver: SliverGrid(
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 2,
                                mainAxisSpacing: 12,
                                crossAxisSpacing: 12,
                                childAspectRatio: 0.72,
                              ),
                          delegate: SliverChildBuilderDelegate(
                            (ctx, i) {
                              if (i == 0) return _addCard(scheme);
                              final a = i - 1;
                              if (a < _authors.length) {
                                return _authorCard(_authors[a], scheme);
                              }
                              return _localCard(
                                _localStories[a - _authors.length],
                                scheme,
                              );
                            },
                            childCount:
                                1 + _authors.length + _localStories.length,
                          ),
                        ),
                      ),
                      if (_feedFailed)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                            child: Text(
                              'Server unreachable — showing stories saved on this phone.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
          );
  }

  /// First card, always there: my photo with a + badge.
  Widget _addCard(ColorScheme scheme) {
    return _cardShell(
      scheme: scheme,
      ringColor: scheme.outlineVariant,
      onTap: () => StoryComposer.showAddSheet(context, onChanged: _load),
      child: Container(
        color: scheme.surfaceContainerHighest,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Stack(
              alignment: Alignment.bottomRight,
              children: [
                UserAvatar(
                  name: _me,
                  color: scheme.primary,
                  radius: 30,
                  imageUrl: _hasAvatar ? ApiClient().avatarUrl(_me) : null,
                ),
                Container(
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    shape: BoxShape.circle,
                    border: Border.all(color: scheme.surface, width: 2),
                  ),
                  padding: const EdgeInsets.all(3),
                  child: Icon(
                    Icons.add_rounded,
                    size: 14,
                    color: scheme.onPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              'Add to story',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }

  /// One author with live stories: newest story as the visual, name
  /// + time under a scrim, view-count pill top right, story-count
  /// pill top left when they have more than one. Unviewed = primary
  /// ring, all viewed = grey ring. My own card says "You".
  Widget _authorCard(_FeedAuthor author, ColorScheme scheme) {
    final newest = author.stories.first;
    final allViewed = author.stories.every(
      (s) => s.viewedByMe || _viewed.contains(s.id),
    );
    final label = author.username == _me
        ? 'You'
        : (author.displayName.isEmpty ? author.username : author.displayName);
    final totalViews = author.stories.fold<int>(
      0,
      (sum, s) => sum + s.viewCount,
    );
    return _cardShell(
      scheme: scheme,
      ringColor: allViewed ? scheme.outlineVariant : scheme.primary,
      onTap: () => _openAuthorViewer(author),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _serverVisual(newest, scheme),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 20, 10, 10),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black87],
                ),
              ),
              child: Row(
                children: [
                  UserAvatar(
                    name: label,
                    color: scheme.primary,
                    radius: 14,
                    imageUrl: author.hasAvatar
                        ? ApiClient().avatarUrl(author.username)
                        : null,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                          ),
                        ),
                        Text(
                          newest.timeLeft,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            top: 8,
            right: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.visibility_rounded,
                    size: 12,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '$totalViews',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (author.stories.length > 1)
            Positioned(
              top: 8,
              left: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '${author.stories.length}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// One posted LOCAL story (server unreachable when posted): its
  /// own thumbnail, no view count (views only exist on the server).
  Widget _localCard(StoryEntry s, ColorScheme scheme) {
    final viewed = _viewed.contains(s.id);
    return _cardShell(
      scheme: scheme,
      ringColor: viewed ? scheme.outlineVariant : scheme.primary,
      onTap: () => _openLocalViewer(s),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _localVisual(s, scheme),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 20, 10, 10),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black87],
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'On this phone',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                  Text(
                    s.timeLeft,
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _serverVisual(ServerStory s, ColorScheme scheme) {
    switch (s.kind) {
      case 'photo':
        return _ServerPhotoCardThumb(story: s);
      case 'video':
        return Container(
          color: scheme.surfaceContainerHighest,
          child: Center(
            child: Icon(
              Icons.play_circle_filled_rounded,
              size: 56,
              color: scheme.primary,
            ),
          ),
        );
      default:
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [AppColors.ownBubble, AppColors.storyGradientTeal],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          alignment: Alignment.center,
          padding: const EdgeInsets.all(16),
          child: Text(
            s.text,
            textAlign: TextAlign.center,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
        );
    }
  }

  Widget _localVisual(StoryEntry s, ColorScheme scheme) {
    switch (s.kind) {
      case StoryKind.photo:
        return Image.file(
          File(s.filePath),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Container(
            color: scheme.surfaceContainerHighest,
            child: const Center(child: Icon(Icons.broken_image_rounded)),
          ),
        );
      case StoryKind.video:
        return Container(
          color: scheme.surfaceContainerHighest,
          child: Center(
            child: Icon(
              Icons.play_circle_filled_rounded,
              size: 56,
              color: scheme.primary,
            ),
          ),
        );
      case StoryKind.text:
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [AppColors.ownBubble, AppColors.storyGradientTeal],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          alignment: Alignment.center,
          padding: const EdgeInsets.all(16),
          child: Text(
            s.text,
            textAlign: TextAlign.center,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
        );
    }
  }

  Widget _cardShell({
    required ColorScheme scheme,
    required Color ringColor,
    required VoidCallback onTap,
    required Widget child,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: ringColor, width: 2.5),
        ),
        child: ClipRRect(borderRadius: BorderRadius.circular(18), child: child),
      ),
    );
  }
}

/// Viewers sheet for a story (v2.0.6): opens at once with a
/// spinner and fills in when the server answers, so the eye tap
/// feels instant even on slow data. The fetch runs in initState;
/// a failure shows a plain message + Retry.
class _ViewersSheet extends StatefulWidget {
  const _ViewersSheet({required this.token, required this.storyId});
  final String token;
  final String storyId;

  @override
  State<_ViewersSheet> createState() => _ViewersSheetState();
}

class _ViewersSheetState extends State<_ViewersSheet> {
  List<StoryViewer>? _viewers;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _viewers = null;
      _error = null;
    });
    try {
      final viewers = await StoryService().viewers(
        widget.token,
        widget.storyId,
      );
      if (mounted) setState(() => _viewers = viewers);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not load viewers.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final viewers = _viewers;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (viewers == null && _error == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: CircularProgressIndicator(),
            )
          else if (_error != null)
            ListTile(
              title: Text(_error!),
              trailing: TextButton(
                onPressed: _load,
                child: const Text('Retry'),
              ),
            )
          else ...[
            ListTile(
              title: Text(
                '${viewers!.length} view${viewers.length == 1 ? '' : 's'}',
              ),
            ),
            if (viewers.isEmpty) const ListTile(title: Text('No views yet.')),
            for (final v in viewers)
              ListTile(
                leading: UserAvatar(
                  name: v.displayName,
                  // v2.6.4: theme variable, not a bare Colors.teal.
                  color: AppColors.storyGradientTeal,
                  imageUrl: v.hasAvatar
                      ? ApiClient().avatarUrl(v.username)
                      : null,
                  avatarKey: v.username,
                ),
                title: Text(v.displayName),
                subtitle: Text('@${v.username}'),
              ),
          ],
        ],
      ),
    );
  }
}

/// One accepted friend in the Buddies tab: username + display
/// name + whether they have an avatar, plus live online state.
class _Buddy {
  _Buddy({
    required this.username,
    required this.displayName,
    required this.hasAvatar,
    this.avatarPath,
  });
  final String username;
  String displayName;
  bool hasAvatar;
  String? avatarPath;
  bool online = false;
}

/// The Buddies tab: every accepted friend as a list — avatar
/// with the shared online dot, display name + @username, tap
/// opens their inbox. Sorted active first (A–Z), then inactive
/// (A–Z), case-insensitive. Black Hole (v2.7.2): hidden friends
/// are NOT listed here at all — see [_loadBuddies].
///
/// "Accepted friend" is exactly FriendRequestStore.accepted —
/// the set the app already maintains: accepting an incoming
/// request, the peer accepting mine, or replying to a request
/// all land there. Presence reuses the Home list's mechanism:
/// GET /users/:u/presence to seed, ChatService.presence live,
/// re-polled every 60 s.
class _BuddiesTab extends StatefulWidget {
  const _BuddiesTab();

  @override
  State<_BuddiesTab> createState() => _BuddiesTabState();
}

class _BuddiesTabState extends State<_BuddiesTab>
    with SingleTickerProviderStateMixin {
  List<_Buddy> _buddies = [];
  bool _loading = true;
  StreamSubscription<Map<String, dynamic>>? _presenceSub;
  Timer? _presenceTimer;
  late final AnimationController _presencePulse;
  TabController? _tabController;

  @override
  void initState() {
    super.initState();
    _presencePulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    _presenceSub = ChatService.instance.presence.listen(_onPresence);
    _presenceTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => _refreshPresence(),
    );
    unawaited(_loadBuddies());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tc = DefaultTabController.of(context);
    if (tc != _tabController) {
      _tabController?.removeListener(_onTabChanged);
      _tabController = tc;
      _tabController?.addListener(_onTabChanged);
    }
  }

  /// Reload every time the Buddies tab is shown — a friend
  /// accepted while the Story page was open must appear without
  /// an app restart.
  void _onTabChanged() {
    if (_tabController?.index == 1) unawaited(_loadBuddies());
  }

  void _onPresence(Map<String, dynamic> p) {
    final username = p['username'] as String? ?? '';
    if (username.isEmpty) return;
    final online = p['online'] as bool? ?? false;
    final i = _buddies.indexWhere((b) => b.username == username);
    if (i < 0 || _buddies[i].online == online) return;
    setState(() {
      _buddies[i].online = online;
      _sortBuddies();
    });
  }

  /// Accepted friends from the store, display names + avatars
  /// from the cached profiles, presence seeded from the server.
  /// Profile refresh runs after the list paints, so an offline
  /// open still shows the list at once.
  ///
  /// Black Hole (v2.7.2): a hidden contact shows NOWHERE — the
  /// Buddies list is the leak the user reported (a Black-Holed
  /// friend was listed here and tapped straight into the inbox),
  /// so hidden usernames never reach [_buddies] at all.
  Future<void> _loadBuddies() async {
    final store = FriendRequestStore.instance;
    await store.load();
    final hidden = await BlackHoleService.loadHiddenChatIds();
    final loaded = <_Buddy>[];
    for (final u in store.accepted) {
      if (BlackHoleService.isUsernameHidden(hidden, u)) continue;
      final p = await LocalDb.instance.getProfileCached(u);
      loaded.add(
        _Buddy(
          username: u,
          displayName: p?.displayName ?? u,
          hasAvatar: p?.hasAvatar ?? false,
          avatarPath: p?.avatarPath,
        ),
      );
    }
    if (!mounted) return;
    setState(() {
      _buddies = loaded;
      _sortBuddies();
      _loading = false;
    });
    unawaited(_refreshPresence());
    unawaited(_refreshProfiles());
  }

  /// Seed presence from GET /users/:u/presence (same endpoint
  /// Home seeds from). A buddy whose presence cannot be fetched
  /// stays offline — never blocks the list.
  Future<void> _refreshPresence() async {
    if (_buddies.isEmpty) return;
    final results = await Future.wait(
      _buddies.map((b) async {
        try {
          final data = await ApiClient().getPresence(b.username);
          return MapEntry(b.username, data['online'] as bool? ?? false);
        } catch (_) {
          return null;
        }
      }),
    );
    if (!mounted) return;
    var changed = false;
    for (final e in results) {
      if (e == null) continue;
      final i = _buddies.indexWhere((b) => b.username == e.key);
      if (i >= 0 && _buddies[i].online != e.value) {
        _buddies[i].online = e.value;
        changed = true;
      }
    }
    if (changed) setState(_sortBuddies);
  }

  /// Display names + avatars from the server (same GET /users/:u
  /// profile Home refreshes from). Updates the cached profile so
  /// the next open is instant and offline-safe.
  Future<void> _refreshProfiles() async {
    if (_buddies.isEmpty) return;
    var changed = false;
    for (final b in _buddies) {
      try {
        final data = await ApiClient().getProfile(b.username);
        final display = data['display_name'] as String?;
        final has = data['has_avatar'] as bool? ?? false;
        final newName = (display != null && display.isNotEmpty)
            ? display
            : b.username;
        if (newName != b.displayName || has != b.hasAvatar) {
          b.displayName = newName;
          b.hasAvatar = has;
          changed = true;
          unawaited(
            LocalDb.instance.setProfile(
              CachedProfile(
                username: b.username,
                displayName: display,
                hasAvatar: has,
                avatarPath: b.avatarPath,
              ),
            ),
          );
        }
      } catch (_) {
        // Offline / unknown user: keep the cached profile.
      }
    }
    if (changed && mounted) setState(_sortBuddies);
  }

  /// Active buddies first, then inactive — A–Z by display name
  /// (case-insensitive) inside each group.
  void _sortBuddies() {
    _buddies.sort((a, b) {
      if (a.online != b.online) return a.online ? -1 : 1;
      return a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
    });
  }

  /// Tap a buddy → their inbox, exactly like opening the same
  /// chat from Home: same `live-<username>` id, same ChatItem
  /// shape, mark read first so the badge clears.
  ///
  /// Black Hole (v2.7.2): the backstop for a stale list — the
  /// contact may have been hidden after this tab loaded, so a
  /// hidden chat still goes through the PIN gate, never straight
  /// into the inbox.
  Future<void> _openBuddyChat(_Buddy buddy) async {
    final me = AuthService.instance.username ?? '';
    final chat = ChatItem(
      id: 'live-${buddy.username}',
      name: buddy.displayName,
      username: buddy.username,
      lastMessage: 'Tap to open chat',
      time: DateTime.now(),
      avatarColor: Theme.of(context).colorScheme.primary,
      online: buddy.online,
      avatarUrl: buddy.hasAvatar ? ApiClient().avatarUrl(buddy.username) : null,
      avatarPath: buddy.avatarPath,
    );
    final opened = await openChatWithHiddenGate(
      context,
      chat,
      open: (c) async {
        if (me.isNotEmpty) {
          await LocalDb.instance.markContactRead(me, c.id);
        }
        if (!mounted) return;
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => ChatScreen(chat: c)),
        );
      },
    );
    if (!opened || !mounted) return;
    unawaited(_loadBuddies());
  }

  double _avatarRadius(BuildContext context) =>
      math.min(Responsive.wPct(context, 0.065), 26.0);

  Widget _buddyRow(_Buddy buddy, ColorScheme scheme) {
    final avatar = UserAvatar(
      name: buddy.displayName,
      color: scheme.primary,
      radius: _avatarRadius(context),
      imageUrl: buddy.hasAvatar ? ApiClient().avatarUrl(buddy.username) : null,
      imageFile: buddy.avatarPath != null ? File(buddy.avatarPath!) : null,
      avatarKey: buddy.username,
    );
    return InkWell(
      onTap: () => _openBuddyChat(buddy),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: Responsive.wPct(context, 0.04),
          vertical: Responsive.hPct(context, 0.012),
        ),
        child: Row(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                avatar,
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: PresenceDot(
                    online: buddy.online,
                    pulse: _presencePulse,
                    dotSize: 13,
                    boxSize: 26,
                  ),
                ),
              ],
            ),
            SizedBox(width: Responsive.wPct(context, 0.035)),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    buddy.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(context, 0.045), 17.0),
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '@${buddy.username}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _tabController?.removeListener(_onTabChanged);
    _presenceSub?.cancel();
    _presenceTimer?.cancel();
    _presencePulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_buddies.isEmpty) {
      return RefreshIndicator(
        onRefresh: _loadBuddies,
        child: ListView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
          ),
          children: [
            SizedBox(height: Responsive.hPct(context, 0.12)),
            Icon(
              Icons.people_outline_rounded,
              size: math.min(Responsive.wPct(context, 0.16), 64.0),
              color: scheme.onSurfaceVariant,
            ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            Text(
              'No buddies yet',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.05), 18.0),
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.008)),
            Text(
              'Friends you accept appear here. Accept a friend request, or send one and wait for them to accept.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    final dividerIndent =
        Responsive.wPct(context, 0.04) +
        _avatarRadius(context) * 2 +
        Responsive.wPct(context, 0.035);
    return RefreshIndicator(
      onRefresh: _loadBuddies,
      child: ListView.separated(
        padding: EdgeInsets.symmetric(
          vertical: Responsive.hPct(context, 0.008),
        ),
        itemCount: _buddies.length,
        separatorBuilder: (_, _) => Divider(
          height: 1,
          thickness: 1,
          indent: dividerIndent,
          endIndent: Responsive.wPct(context, 0.04),
          color: scheme.outlineVariant.withValues(alpha: 0.5),
        ),
        itemBuilder: (context, i) => _buddyRow(_buddies[i], scheme),
      ),
    );
  }
}

/// Round photo thumbnail for a server story: fetches the bytes once
/// with the Bearer token (Image.network cannot send auth headers).
class _ServerPhotoThumb extends StatefulWidget {
  const _ServerPhotoThumb({required this.story, required this.size});
  final ServerStory story;
  final double size;

  @override
  State<_ServerPhotoThumb> createState() => _ServerPhotoThumbState();
}

class _ServerPhotoThumbState extends State<_ServerPhotoThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    final token = AuthService.instance.token;
    if (token != null) {
      // v2.0.8: thumb first (server 1.1.3) — same fallback as the
      // grid card: no thumb yet means the full bytes.
      StoryService()
          .storyThumbBytes(token, widget.story)
          .then((b) {
            if (mounted) setState(() => _bytes = b);
          })
          .catchError((_) {
            StoryService()
                .storyMediaBytes(token, widget.story)
                .then((b) {
                  if (mounted) setState(() => _bytes = b);
                })
                .catchError((_) {});
          });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_bytes == null) {
      return Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
        ),
        child: const Icon(Icons.photo_rounded),
      );
    }
    return ClipOval(
      child: Image.memory(
        _bytes!,
        width: widget.size,
        height: widget.size,
        fit: BoxFit.cover,
        // v2.0.4: decode at thumb size, not full resolution.
        cacheWidth: (widget.size * 2).toInt(),
      ),
    );
  }
}

enum _AddChoice { text, photo, video }

class _StoryViewer extends StatefulWidget {
  // v2.6.9: the local viewer used to take a single entry, so it
  // could never navigate — it now takes the whole local list
  // with the opened index, like _ServerStoryViewer takes an
  // author, and tap zones + slide work the same way here.
  const _StoryViewer({
    required this.entries,
    required this.initialIndex,
    required this.onDelete,
  });
  final List<StoryEntry> entries;
  final int initialIndex;
  final void Function(StoryEntry entry) onDelete;

  @override
  State<_StoryViewer> createState() => _StoryViewerState();
}

class _StoryViewerState extends State<_StoryViewer>
    with TickerProviderStateMixin {
  late int _index;
  VideoPlayerController? _videoCtrl;
  bool _videoReady = false;
  bool _videoInitializing = false;
  // v2.6.9: long-press pause (see video GestureDetector) — tap
  // navigates now, so pause moved to long-press.
  bool _longPressPaused = false;
  // v2.6.9: slide navigation — two phases, out then in, driven
  // by one controller. _slidePhase: 0 idle, 1 sliding out,
  // 2 sliding in. _sliding blocks re-entrant navigation.
  late final AnimationController _slideCtrl;
  int _slidePhase = 0;
  int _slideDirection = 1;
  bool _sliding = false;

  StoryEntry get _entry => widget.entries[_index];

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex;
    _slideCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    _loadCurrent();
  }

  /// Start the video for the current entry (local file — fast,
  /// but initialise can still hang on a bad file, so it is
  /// capped). The id check drops a stale load: a slow init for
  /// an entry the user already swiped away from must never mark
  /// the new entry ready.
  Future<void> _loadCurrent() async {
    await _disposeVideo();
    final s = _entry;
    if (s.kind != StoryKind.video) return;
    final c = VideoPlayerController.file(File(s.filePath));
    _videoCtrl = c;
    _videoInitializing = true;
    try {
      await c.initialize().timeout(const Duration(seconds: 10));
    } catch (_) {
    } finally {
      _videoInitializing = false;
    }
    if (!mounted || _entry.id != s.id) return;
    setState(() => _videoReady = true);
    try {
      await c.play().timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// Dispose the video controller safely: if initialise() is
  /// still running, wait for it to finish first — disposing
  /// mid-initialise crashed the viewer black (same guard as
  /// _ServerStoryViewerState._disposeVideo).
  Future<void> _disposeVideo() async {
    final c = _videoCtrl;
    _videoCtrl = null;
    _videoReady = false;
    _longPressPaused = false;
    if (c == null) return;
    if (_videoInitializing) {
      try {
        await c.initialize().timeout(const Duration(seconds: 10));
      } catch (_) {}
    }
    try {
      await c.dispose();
    } catch (_) {}
  }

  /// Tap navigation (v2.6.9): left half = previous, right half
  /// = next. At the first item a left tap does nothing (the
  /// chevron is hidden there too); at the last item a right tap
  /// closes the viewer — the standard stories behaviour — so the
  /// user is never stuck on the last item.
  Future<void> _go(int delta) async {
    if (_sliding) return;
    final next = _index + delta;
    if (next < 0) return;
    if (next >= widget.entries.length) {
      if (mounted) Navigator.pop(context);
      return;
    }
    _sliding = true;
    _slideDirection = delta;
    _slidePhase = 1;
    await _slideCtrl.forward(from: 0);
    if (!mounted) return;
    // Swap mid-flight: the old video is disposed here, after it
    // has slid off-screen, so no disposed controller is ever
    // built during the animation.
    setState(() => _index = next);
    _loadCurrent();
    _slidePhase = 2;
    await _slideCtrl.forward(from: 0);
    if (!mounted) return;
    _slidePhase = 0;
    _sliding = false;
  }

  bool get _canTapNavigate => _entry.kind != StoryKind.video || _videoReady;

  void _onTapUp(TapUpDetails details) {
    if (!_canTapNavigate) return;
    final w = MediaQuery.of(context).size.width;
    _go(details.localPosition.dx < w / 2 ? -1 : 1);
  }

  /// v2.6.9: tap zones + slide. Wraps the viewer body so a tap
  /// anywhere on the left half goes to the previous story and
  /// anywhere on the right half to the next. The AppBar and the
  /// bottom bar sit outside the body, so their buttons keep
  /// working. The slide is two-phase (out, then in) so the
  /// outgoing video is disposed only once it is off-screen.
  Widget _tapNav({required Widget child}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: _onTapUp,
      child: AnimatedBuilder(
        animation: _slideCtrl,
        builder: (context, child) {
          final v = _slideCtrl.value;
          final dx = _slidePhase == 0
              ? 0.0
              : _slidePhase == 1
              ? -_slideDirection * v
              : _slideDirection * (1 - v);
          return Transform.translate(
            offset: Offset(dx * MediaQuery.of(context).size.width, 0),
            child: child,
          );
        },
        child: child,
      ),
    );
  }

  @override
  void dispose() {
    _slideCtrl.dispose();
    unawaited(_disposeVideo());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = _entry;
    final total = widget.entries.length;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        // v2.0.4: viewer title smaller (user, 2026-12-05) — the
        // default AppBar title (22) dominated the header.
        title: Text(
          '${s.timeLeft} · ${s.visibilityLabel}'
          '${total > 1 ? '  (${_index + 1}/$total)' : ''}',
          style: TextStyle(
            fontSize: math.min(Responsive.wPct(context, 0.04), 15.0),
          ),
        ),
        actions: [
          // v2.6.9: chevrons, same as the server viewer — a
          // second way to navigate besides tapping the halves.
          if (_index > 0)
            IconButton(
              icon: const Icon(Icons.chevron_left_rounded),
              tooltip: 'Newer story',
              onPressed: () => _go(-1),
            ),
          if (_index < total - 1)
            IconButton(
              icon: const Icon(Icons.chevron_right_rounded),
              tooltip: 'Older story',
              onPressed: () => _go(1),
            ),
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded),
            tooltip: 'Delete story',
            onPressed: () {
              widget.onDelete(s);
              Navigator.pop(context);
            },
          ),
        ],
      ),
      body: _tapNav(
        child: Center(
          child: switch (s.kind) {
            StoryKind.photo => InteractiveViewer(
              child: Image.file(
                File(s.filePath),
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => const Text(
                  'Story file is gone.',
                  style: TextStyle(color: Colors.white),
                ),
              ),
            ),
            StoryKind.video =>
              _videoReady && _videoCtrl != null
                  ? GestureDetector(
                      // v2.6.9: tap navigates now (outer tap layer),
                      // so pause moved to LONG-PRESS — hold to
                      // pause, release to resume; a long-press on
                      // a paused / finished video replays it.
                      onLongPressStart: (_) async {
                        final c = _videoCtrl;
                        if (c == null) return;
                        if (c.value.isPlaying) {
                          await c.pause();
                          if (mounted) {
                            setState(() => _longPressPaused = true);
                          }
                        } else {
                          if (c.value.position >= c.value.duration) {
                            await c.seekTo(Duration.zero);
                          }
                          await c.play();
                          if (mounted) {
                            setState(() => _longPressPaused = false);
                          }
                        }
                      },
                      onLongPressEnd: (_) async {
                        if (!_longPressPaused) return;
                        await _videoCtrl?.play();
                        if (mounted) {
                          setState(() => _longPressPaused = false);
                        }
                      },
                      onLongPressCancel: () async {
                        if (!_longPressPaused) return;
                        await _videoCtrl?.play();
                        if (mounted) {
                          setState(() => _longPressPaused = false);
                        }
                      },
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          AspectRatio(
                            aspectRatio: _videoCtrl!.value.aspectRatio,
                            child: VideoPlayer(_videoCtrl!),
                          ),
                          if (_longPressPaused)
                            const Icon(
                              Icons.pause_circle_filled_rounded,
                              size: 64,
                              color: Colors.white70,
                            )
                          else if (!_videoCtrl!.value.isPlaying)
                            const Icon(
                              Icons.play_circle_filled_rounded,
                              size: 64,
                              color: Colors.white70,
                            ),
                        ],
                      ),
                    )
                  : const CircularProgressIndicator(color: Colors.white),
            StoryKind.text => Container(
              width: double.infinity,
              height: double.infinity,
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  colors: [AppColors.ownBubble, AppColors.storyGradientTeal],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              alignment: Alignment.center,
              padding: const EdgeInsets.all(32),
              child: Text(
                s.text,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 26,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          },
        ),
      ),
    );
  }
}

/// Viewer for one author's server stories, newest first, with
/// prev/next. Records the view on the server when each story opens.
/// Own stories show the view count + a Viewers sheet (profile pic,
/// name/@username, from GET /stories/:id/viewers) and Delete.
class _ServerStoryViewer extends StatefulWidget {
  const _ServerStoryViewer({
    required this.author,
    required this.isMine,
    required this.onDelete,
    required this.onChanged,
  });
  final _FeedAuthor author;
  final bool isMine;
  final Future<void> Function(ServerStory story) onDelete;
  final VoidCallback onChanged;

  @override
  State<_ServerStoryViewer> createState() => _ServerStoryViewerState();
}

class _ServerStoryViewerState extends State<_ServerStoryViewer>
    with TickerProviderStateMixin {
  int _index = 0;
  Uint8List? _bytes;
  VideoPlayerController? _videoCtrl;
  bool _videoReady = false;
  bool _loading = true;
  // Download progress 0..1 (v2.0.6): "Loading…" with a percent
  // beats a bare spinner on slow data — the user can see it is
  // actually arriving.
  // v2.6.9: a ValueNotifier, not a setState field. The old code
  // rebuilt the WHOLE viewer (video widget included) on every
  // download chunk, dozens of times a second — the main lag
  // suspect. Now only the small loading label rebuilds, via
  // ValueListenableBuilder, and only when the shown % changes.
  final ValueNotifier<double> _progressN = ValueNotifier<double>(0);
  double get _progress => _progressN.value;
  // v2.6.9: long-press pause (see video GestureDetector) — tap
  // navigates now, so pause moved to long-press.
  bool _longPressPaused = false;
  // v2.6.9: slide navigation — two phases, out then in, driven
  // by one controller. _slidePhase: 0 idle, 1 sliding out,
  // 2 sliding in. _sliding blocks re-entrant navigation (which
  // also closes the old rapid-tap race where two _openCurrent
  // calls could interleave).
  late final AnimationController _slideCtrl;
  int _slidePhase = 0;
  int _slideDirection = 1;
  bool _sliding = false;
  // True while a video controller is still initialising (v2.0.6):
  // disposing mid-initialise can crash the video player, so
  // dispose waits for it (see _disposeVideo).
  bool _videoInitializing = false;
  // Why the media failed to load, in the user's words — set by
  // _openCurrent. Before v1.4.19 every failure showed the same bare
  // 'Could not load this story.' (and video stories spun forever),
  // which hid the real cause: most often the server's story file
  // was wiped by a redeploy while the story row survived (fixed
  // server-side in 0.6.8 by backing story media up like avatars).
  String? _mediaError;
  // v2.5.5 — stuck-after-100% watchdog: the viewer's download
  // future can stall AFTER the last byte arrives (user's video
  // 2026-12-06 11:01: the log proved all 35,044 bytes arrived,
  // yet the viewer sat on "Loading… 100%" for 5+ s). The timer
  // fires only once progress hits 100% and the spinner is still
  // up 4 s later, so a slow download is never interrupted.
  Timer? _stuckTimer;

  ServerStory get _story => widget.author.stories[_index];
  String? get _token => AuthService.instance.token;

  @override
  void initState() {
    super.initState();
    _slideCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    _openCurrent();
  }

  /// Human-readable reason for a media failure: expired vs. the
  /// server file gone (404 — the pre-0.6.8 redeploy wipe) vs. no
  /// connection vs. anything else.
  String _errorFor(Object e, ServerStory story) {
    if (story.isExpired) return 'This story has expired.';
    // v2.0.5: a load that never returns (slow data, a hung video
    // init) is now timed out instead of spinning forever — say
    // so, and offer Retry.
    // v2.5.0: the download RESUMES — what arrived is saved in the
    // .part file, so Retry continues from the shown % instead of
    // starting over. Say that, or the user thinks the % was lost.
    if (e is TimeoutException) {
      if (_progress > 0) {
        return 'Paused at ${(_progress * 100).round()}% — progress is saved, tap Retry to continue downloading.';
      }
      return 'Taking too long — check your connection and tap Retry.';
    }
    final msg = e is ApiException ? e.message : e.toString();
    if (msg.contains('(404)') || msg.contains('is gone')) {
      return "This story's media is no longer available on the server.";
    }
    if (msg.contains('Could not reach')) {
      return 'No connection — tap Retry to try again.';
    }
    return 'Could not load this story.';
  }

  /// True when [story] is still the story on screen — a slow
  /// download for a story the user already swiped away from must
  /// never clobber the new story's bytes / video / error (v2.6.9:
  /// rapid taps used to let a stale _openCurrent finish after
  /// the index had moved on).
  bool _isCurrent(ServerStory story) =>
      mounted &&
      _index >= 0 &&
      _index < widget.author.stories.length &&
      widget.author.stories[_index].id == story.id;

  /// Rescue for the stuck-after-100% viewer (see _stuckTimer):
  /// if the download future never settles although every byte
  /// arrived, the complete file is already on disk — read it
  /// straight from the cache (final file, else the part file)
  /// instead of waiting on the stuck future, and log it, so the
  /// next logcat names the step that stuck instead of guessing.
  void _armStuckWatchdog(ServerStory story) {
    _stuckTimer?.cancel();
    _stuckTimer = Timer(const Duration(seconds: 4), () async {
      if (!mounted || !_loading || !_isCurrent(story)) return;
      print(
        'Tabut story: watchdog fired for ${story.id} — '
        '100% shown but still loading',
      );
      final rescued = await StoryService.cachedOrPartialPhotoBytes(story);
      if (!mounted) return;
      if (rescued != null && rescued.isNotEmpty) {
        print(
          'Tabut story: watchdog rescued ${story.id} '
          '(${rescued.length} bytes from disk)',
        );
        setState(() {
          _bytes = rescued;
          _loading = false;
        });
      } else {
        print('Tabut story: watchdog found no usable bytes for ${story.id}');
        setState(() {
          _mediaError = 'Could not load this story.';
          _loading = false;
        });
      }
    });
  }

  Future<void> _openCurrent() async {
    final token = _token;
    final story = _story;
    // v2.6.9: progress reset goes through the notifier (no
    // whole-viewer rebuild for a 0% label).
    _progressN.value = 0;
    setState(() {
      _loading = true;
      _bytes = null;
      _videoReady = false;
      _mediaError = null;
    });
    await _disposeVideo();
    if (token != null) {
      // v2.0.4: the view is recorded fire-and-forget — awaiting it
      // first cost a whole round trip before the media download
      // even started, half of the slow open on weak data.
      StoryService().viewStory(token, story.id).ignore();
      if (story.kind == 'photo' || story.kind == 'video') {
        try {
          if (story.kind == 'photo') {
            // Cached (memory/disk) — instant when the feed thumb
            // already fetched this story, or it was opened before.
            // v2.0.6: streamed download, 180 s cap + progress —
            // the old 60 s http.get killed a photo on slow data
            // before it could finish.
            final b = await StoryService()
                .storyMediaBytes(
                  token,
                  story,
                  onProgress: (p) {
                    // v2.6.9: notify only the loading label, and
                    // only when the shown % actually changes.
                    if (mounted) {
                      final shown = (p * 100).round();
                      if (shown != (_progressN.value * 100).round()) {
                        _progressN.value = p;
                      }
                    }
                    // v2.5.5: all bytes arrived — if the spinner
                    // is still up 4 s from now, the future after
                    // the last chunk is stuck; the watchdog reads
                    // the complete file straight from disk.
                    if (p >= 1.0) _armStuckWatchdog(story);
                  },
                )
                .timeout(const Duration(seconds: 180));
            _stuckTimer?.cancel();
            print(
              'Tabut story: viewer download returned '
              'id=${story.id} bytes=${b.length}',
            );
            if (!_isCurrent(story)) return;
            setState(() => _bytes = b);
          } else {
            // Cached video file — no download when already seen.
            final file = await StoryService()
                .storyMediaFile(
                  token,
                  story,
                  onProgress: (p) {
                    // v2.6.9: see the photo branch — label only,
                    // only when the shown % changes.
                    if (mounted) {
                      final shown = (p * 100).round();
                      if (shown != (_progressN.value * 100).round()) {
                        _progressN.value = p;
                      }
                    }
                  },
                )
                .timeout(const Duration(seconds: 180));
            if (!_isCurrent(story)) return;
            final c = VideoPlayerController.file(file);
            _videoCtrl = c;
            // v2.0.5: initialise() on a bad file can hang with
            // no timeout of its own — cap it too, or a video
            // story spins forever even after loading finished.
            // v2.0.6: track the initialise so dispose never kills
            // the controller mid-initialise (that crashed the
            // viewer black on delete).
            _videoInitializing = true;
            try {
              await c.initialize().timeout(ApiConfig.longTimeout);
            } finally {
              _videoInitializing = false;
            }
            if (!_isCurrent(story)) return;
            setState(() => _videoReady = true);
            // Play failing must never put the spinner back: the
            // video is loaded, the user can tap to play.
            try {
              await c.play().timeout(const Duration(seconds: 10));
            } catch (_) {}
          }
        } catch (e) {
          _stuckTimer?.cancel();
          print('Tabut story: viewer load failed id=${story.id}: $e');
          // v2.0.5: drop this story's cached media on failure,
          // so Retry re-downloads instead of re-reading the same
          // bad / empty cache file and failing the same way.
          await StoryService.clearCachedMedia(story.id);
          // Was `catch (_) {}` — the failure was swallowed, so a
          // photo showed the bare error text and a video spun
          // forever. Keep the story entry; say why, offer Retry.
          // v2.6.9: a stale failure must not paint its error on
          // the story the user has already moved to.
          if (_isCurrent(story)) {
            setState(() => _mediaError = _errorFor(e, story));
          }
        }
      }
      // Warm the next story's media into the cache while this one
      // shows — one ahead only, never the whole list. Runs for text
      // stories too, and even when this story failed to load.
      _prefetchNext();
    }
    // v2.6.9: only the current story may clear its own spinner —
    // a stale load finishing after a navigation must not hide
    // the new story's loading state.
    if (_isCurrent(story)) setState(() => _loading = false);
  }

  /// Next story's photo, warmed into the shared cache while this
  /// one shows — one ahead only (mobile data: never prefetch the
  /// whole list). A tap to the next photo story then opens at
  /// once, from the disk cache instead of a fresh download.
  /// v2.6.9: photos ONLY now. Videos used to prefetch too, but
  /// downloading a whole video ahead costs mobile data and
  /// memory on low-end phones; a video story downloads when
  /// opened, with progress.
  void _prefetchNext() {
    final token = _token;
    if (token == null) return;
    final next = _index + 1;
    if (next >= widget.author.stories.length) return;
    final s = widget.author.stories[next];
    if (s.kind == 'photo') {
      StoryService().storyMediaBytes(token, s).ignore();
    }
  }

  /// Slide to the next / previous story (v2.6.9): the old code
  /// did an instant `setState(() => _index = next)` — a hard
  /// cut. Now the current content slides out (180 ms), the index
  /// swaps mid-flight (the old video is disposed only once it is
  /// off-screen, so no disposed controller is ever built), and
  /// the new content slides in (180 ms). At the first item a
  /// left move does nothing (the chevron is hidden there too);
  /// at the last item a right move closes the viewer — the
  /// standard stories behaviour — so the user is never stuck on
  /// the last item. While a slide runs, further moves are
  /// ignored, which also closes the old rapid-tap race where
  /// two _openCurrent calls could interleave.
  Future<void> _go(int delta) async {
    if (_sliding) return;
    final next = _index + delta;
    if (next < 0) return;
    if (next >= widget.author.stories.length) {
      if (mounted) Navigator.pop(context);
      return;
    }
    _sliding = true;
    _slideDirection = delta;
    _stuckTimer?.cancel();
    _slidePhase = 1;
    await _slideCtrl.forward(from: 0);
    if (!mounted) return;
    setState(() => _index = next);
    _openCurrent();
    _slidePhase = 2;
    await _slideCtrl.forward(from: 0);
    if (!mounted) return;
    _slidePhase = 0;
    _sliding = false;
  }

  /// Tap zones (v2.6.9): the body is one tap layer — left half
  /// = previous story, right half = next story. Only active
  /// while the current item's media is actually showing, so a
  /// tap on the Retry button (error state) or on the loading
  /// spinner can never navigate by accident.
  bool get _canTapNavigate {
    if (_loading || _mediaError != null) return false;
    final s = _story;
    if (s.kind == 'text') return true;
    if (s.kind == 'photo') return _bytes != null;
    return _videoReady;
  }

  void _onTapUp(TapUpDetails details) {
    if (!_canTapNavigate) return;
    final w = MediaQuery.of(context).size.width;
    _go(details.localPosition.dx < w / 2 ? -1 : 1);
  }

  /// v2.6.9: tap zones + slide. Wraps the viewer body so a tap
  /// anywhere on the left half goes to the previous story and
  /// anywhere on the right half to the next. The AppBar and the
  /// bottom bar sit outside the body, so the chevrons, the
  /// viewers eye and Delete keep working.
  Widget _tapNav({required Widget child}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: _onTapUp,
      child: AnimatedBuilder(
        animation: _slideCtrl,
        builder: (context, child) {
          final v = _slideCtrl.value;
          final dx = _slidePhase == 0
              ? 0.0
              : _slidePhase == 1
              ? -_slideDirection * v
              : _slideDirection * (1 - v);
          return Transform.translate(
            offset: Offset(dx * MediaQuery.of(context).size.width, 0),
            child: child,
          );
        },
        child: child,
      ),
    );
  }

  /// Shown instead of the media when loading failed: the real
  /// reason (not just 'Could not load') plus a Retry button. The
  /// story entry itself is never dropped because its media failed.
  Widget _mediaErrorWidget() {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.broken_image_outlined,
            size: 48,
            color: Colors.white70,
          ),
          const SizedBox(height: 16),
          Text(
            _mediaError ?? 'Could not load this story.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 16),
          ),
          const SizedBox(height: 16),
          // v1.7.0: shared pill — neutral (was tonal).
          // v2.0.5: Retry clears the cached media first — without
          // this it would just re-read the same bad cache file.
          BuraqPillButton(
            label: 'Retry',
            onPressed: () async {
              await StoryService.clearCachedMedia(_story.id);
              _openCurrent();
            },
            variant: BuraqPillVariant.neutral,
          ),
        ],
      ),
    );
  }

  /// Eye (v2.0.6): the sheet opens AT ONCE with a spinner and
  /// the viewer list fills in when the server answers — the old
  /// code awaited the network BEFORE showing anything, so on slow
  /// data a tap looked dead for seconds and three taps seemed to
  /// do nothing at all.
  Future<void> _showViewers() async {
    final token = _token;
    if (token == null || !mounted) return;
    final storyId = _story.id;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => _ViewersSheet(token: token, storyId: storyId),
    );
  }

  /// Dispose the video controller safely: if initialise() is
  /// still running, wait for it to finish first — disposing
  /// mid-initialise crashed the viewer to a black screen.
  Future<void> _disposeVideo() async {
    final c = _videoCtrl;
    _videoCtrl = null;
    _videoReady = false;
    if (c == null) return;
    if (_videoInitializing) {
      try {
        await c.initialize().timeout(const Duration(seconds: 10));
      } catch (_) {}
    }
    try {
      await c.dispose();
    } catch (_) {}
  }

  @override
  void dispose() {
    _stuckTimer?.cancel();
    _slideCtrl.dispose();
    _progressN.dispose();
    // v2.0.6: safe dispose (see _disposeVideo) — a bare dispose
    // here crashed the viewer black when a video was still
    // initialising.
    unawaited(_disposeVideo());
    // v2.0.4: the cached video file stays on disk (app-private
    // `story_media/`) so reopening the story plays at once.
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = _story;
    final total = widget.author.stories.length;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        // v2.0.4: viewer title smaller (user, 2026-12-05) — the
        // default AppBar title (22) dominated the header.
        title: Text(
          '${widget.author.displayName.isEmpty ? widget.author.username : widget.author.displayName}'
          ' · ${s.timeLeft} · ${s.visibilityLabel}'
          '${total > 1 ? '  (${_index + 1}/$total)' : ''}',
          style: TextStyle(
            fontSize: math.min(Responsive.wPct(context, 0.04), 15.0),
          ),
        ),
        actions: [
          if (_index > 0)
            IconButton(
              icon: const Icon(Icons.chevron_left_rounded),
              tooltip: 'Newer story',
              onPressed: () => _go(-1),
            ),
          if (_index < total - 1)
            IconButton(
              icon: const Icon(Icons.chevron_right_rounded),
              tooltip: 'Older story',
              onPressed: () => _go(1),
            ),
        ],
      ),
      body: _tapNav(
        child: Center(
          child: _loading
              // v2.0.4: a first-time (uncached) load shows a labelled
              // spinner instead of a bare one on black.
              // v2.0.6: + the download percent, so slow data visibly
              // makes progress instead of looking stuck.
              // v2.6.9: the label listens to the progress notifier
              // directly — the download no longer rebuilds the
              // whole viewer on every chunk.
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(color: Colors.white),
                    const SizedBox(height: 16),
                    ValueListenableBuilder<double>(
                      valueListenable: _progressN,
                      builder: (_, p, _) => Text(
                        p > 0 ? 'Loading… ${(p * 100).round()}%' : 'Loading…',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ],
                )
              : s.kind == 'text'
              ? Container(
                  width: double.infinity,
                  height: double.infinity,
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        AppColors.ownBubble,
                        AppColors.storyGradientTeal,
                      ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                  ),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(32),
                  child: Text(
                    s.text,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                )
              : s.kind == 'photo'
              ? (_bytes == null
                    ? _mediaErrorWidget()
                    : InteractiveViewer(
                        child: Image.memory(
                          _bytes!,
                          fit: BoxFit.contain,
                          // v2.0.4: decode at ~2x screen width, not
                          // full camera resolution — faster first paint,
                          // less memory.
                          cacheWidth: Responsive.wPct(context, 2.0).toInt(),
                        ),
                      ))
              : _videoReady && _videoCtrl != null
              ? GestureDetector(
                  // v2.6.9: tap navigates now (outer tap layer), so
                  // pause moved to LONG-PRESS — hold to pause,
                  // release to resume; a long-press on a paused /
                  // finished video replays it.
                  onLongPressStart: (_) async {
                    final c = _videoCtrl;
                    if (c == null) return;
                    if (c.value.isPlaying) {
                      await c.pause();
                      if (mounted) setState(() => _longPressPaused = true);
                    } else {
                      if (c.value.position >= c.value.duration) {
                        await c.seekTo(Duration.zero);
                      }
                      await c.play();
                      if (mounted) setState(() => _longPressPaused = false);
                    }
                  },
                  onLongPressEnd: (_) async {
                    if (!_longPressPaused) return;
                    await _videoCtrl?.play();
                    if (mounted) setState(() => _longPressPaused = false);
                  },
                  onLongPressCancel: () async {
                    if (!_longPressPaused) return;
                    await _videoCtrl?.play();
                    if (mounted) setState(() => _longPressPaused = false);
                  },
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      AspectRatio(
                        aspectRatio: _videoCtrl!.value.aspectRatio,
                        child: VideoPlayer(_videoCtrl!),
                      ),
                      if (_longPressPaused)
                        const Icon(
                          Icons.pause_circle_filled_rounded,
                          size: 64,
                          color: Colors.white70,
                        )
                      else if (!_videoCtrl!.value.isPlaying)
                        const Icon(
                          Icons.play_circle_filled_rounded,
                          size: 64,
                          color: Colors.white70,
                        ),
                    ],
                  ),
                )
              : _mediaError != null
              ? _mediaErrorWidget()
              : const CircularProgressIndicator(color: Colors.white),
        ),
      ),
      // Bottom bar: eye + view count on the left, delete on the
      // right (own stories only). The count is public — everyone
      // sees it (v2.7.0, user rule). Tapping the eye opens the
      // viewers sheet for own stories; on other people's stories
      // it only explains that WHO viewed is owner-only — it never
      // asks the server for viewers (see _viewsChip).
      bottomNavigationBar: Container(
        color: Colors.black,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: SafeArea(
          top: false,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _viewsChip(s.viewCount),
              if (widget.isMine)
                IconButton(
                  icon: const Icon(Icons.delete_outline_rounded),
                  color: Colors.white,
                  tooltip: 'Delete story',
                  onPressed: () {
                    // Pop at once — the delete + feed reload run
                    // behind the Story tab, never in front of it.
                    final doomed = s;
                    Navigator.pop(context);
                    unawaited(widget.onDelete(doomed));
                    widget.onChanged();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// Eye icon with the view-count number next to it. The count
  /// is public — shown on everyone's stories (v2.7.0, user rule).
  /// Own stories: tapping it opens the viewers sheet. Other
  /// people's stories: tapping it only explains that WHO viewed
  /// is owner-only — it must NEVER call the viewers endpoint
  /// (the server would answer 403 anyway; the app does not even
  /// attempt the fetch).
  Widget _viewsChip(int count) {
    final chip = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.visibility_rounded, color: Colors.white, size: 20),
        const SizedBox(width: 6),
        Text(
          '$count',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
    if (widget.isMine) {
      return InkWell(
        onTap: _showViewers,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: chip,
        ),
      );
    }
    return InkWell(
      onTap: () {
        // v2.7.0 — non-owner tap: explanation only, no network.
        // Who viewed is visible to the story's author alone.
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Only the person who posted this story can see who viewed it.',
            ),
            duration: Duration(seconds: 3),
          ),
        );
      },
      borderRadius: BorderRadius.circular(20),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: chip,
      ),
    );
  }
}

// ─── Modern text-story bottom sheet (v2.6.1) ─────────────────────────────────
/// Full-bleed gradient bottom sheet for composing a text story.
/// Replaces the plain AlertDialog with a modern card design:
/// gradient background, large editable text, live char counter, Post pill.
class _TextStorySheet extends StatefulWidget {
  const _TextStorySheet({required this.controller});
  final TextEditingController controller;

  @override
  State<_TextStorySheet> createState() => _TextStorySheetState();
}

class _TextStorySheetState extends State<_TextStorySheet> {
  int _len = 0;

  static const _max = 200;

  // v2.6.4: NO hardcoded colours here any more. The sheet used
  // to rotate through five hardcoded pastel pairs (purple/pink/
  // cyan…) that matched nothing in the theme — the user asked
  // for colour variables only. The background is now the one
  // theme pair from AppColors.textStoryGradient (the same pair
  // the posted card and the full-screen viewer already used),
  // so the composer previews exactly what gets posted. The
  // length no longer changes the colour: it only drives the
  // char counter.
  List<Color> get _gradient => AppColors.textStoryGradient;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(() {
      if (mounted) setState(() => _len = widget.controller.text.length);
    });
  }

  @override
  Widget build(BuildContext context) {
    // v2.6.4: the unused `scheme` local is gone (it was a
    // leftover — the sheet paints only in white-on-gradient,
    // so the theme scheme was never read here).
    final bottom = MediaQuery.of(context).viewInsets.bottom;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: EdgeInsets.only(bottom: bottom),
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        gradient: LinearGradient(
          colors: _gradient,
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Drag handle
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white38,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              // Header row
              Row(
                children: [
                  const Icon(
                    Icons.edit_rounded,
                    color: Colors.white70,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'Text story',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                    ),
                  ),
                  const Spacer(),
                  // Char counter pill
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: _len > _max * 0.85
                          ? Colors.red.withOpacity(0.85)
                          : Colors.white24,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '$_len/$_max',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              // Text input card
              Container(
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.white30, width: 1),
                ),
                child: TextField(
                  controller: widget.controller,
                  autofocus: true,
                  maxLength: _max,
                  maxLines: 5,
                  minLines: 3,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.w500,
                    height: 1.5,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Share something with your friends…',
                    hintStyle: const TextStyle(
                      color: Colors.white54,
                      fontSize: 15,
                    ),
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                    counterText: '', // hide built-in counter — we have ours
                  ),
                ),
              ),
              const SizedBox(height: 20),
              // Action row
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(context),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white54),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                      child: const Text(
                        'Cancel',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton.icon(
                      onPressed: _len == 0
                          ? null
                          : () => Navigator.pop(
                              context,
                              widget.controller.text.trim(),
                            ),
                      icon: const Icon(Icons.send_rounded, size: 18),
                      label: const Text(
                        'Post',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 16,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: _gradient.first,
                        disabledBackgroundColor: Colors.white30,
                        disabledForegroundColor: Colors.white54,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        elevation: 0,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
