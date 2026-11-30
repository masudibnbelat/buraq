import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/friend_requests.dart';
import '../services/story_service.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

enum StoryKind { photo, video, text }

enum StoryVisibility { public, friends, specific }

/// Stories: server-backed first, local-only fallback.
///
/// The server (src/stories.rs) owns the truth: POST /stories,
/// GET /stories/feed, POST /stories/:id/view, GET /stories/:id/viewers.
/// It enforces the 24h expiry (feed excludes expired, the janitor
/// deletes them) and the audience — Public = any logged-in user,
/// Friends = the accepted-chat snapshot sent at post time (the
/// server has no friend graph; friend requests are local-only, so
/// this phone expands Friends to its accepted list when posting),
/// Specific = exactly the usernames chosen (any count). Only the
/// selected audience can fetch or view a story.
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
    this.visibility = StoryVisibility.public,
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
      case StoryVisibility.public:
        return 'Public';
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
      (v) => v.name == (j['visibility'] as String? ?? 'public'),
      orElse: () => StoryVisibility.public,
    ),
    visibleTo: (j['visibleTo'] as List? ?? [])
        .map((e) => e.toString())
        .toList(),
  );
}

/// One author in the feed, with their (unexpired, visible-to-me)
/// stories newest-first. The bubble row shows one bubble per author,
/// Messenger-style; tapping it watches that author's stories in order.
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

/// Messenger-style stories row for the Home tab: round bubbles in a
/// horizontal row. First is always "Add to story" — my profile photo
/// with a round ring and a + badge. Then one bubble per author with a
/// live story (my own included), with a coloured ring (tap to watch).
/// No separate Stories tab any more.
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
    final raw = prefs.getString(_key);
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
    if (mounted) setState(() => _stories = alive);
    await _save(alive);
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
      final feed = await StoryService().fetchFeed(token);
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
      if (mounted) {
        setState(() => _authors = order.map((u) => grouped[u]!).toList());
      }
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

  /// Audience list the server enforces for this post. Friends =
  /// my accepted chats right now (snapshot); Specific = the chosen
  /// usernames; Public = empty (server ignores it).
  Future<List<String>> _audienceFor(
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

  String _serverVisibility(StoryVisibility v) => switch (v) {
    StoryVisibility.friends => 'friends',
    StoryVisibility.specific => 'specific',
    StoryVisibility.public => 'public',
  };

  String _serverKind(StoryKind k) => switch (k) {
    StoryKind.photo => 'photo',
    StoryKind.video => 'video',
    StoryKind.text => 'text',
  };

  void _openViewer(StoryEntry s) {
    _markViewed(s.id);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            _StoryViewer(entry: s, onDelete: () => _deleteLocalStory(s)),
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

  /// Add-story sheet: pick the type, then the visibility.
  Future<void> _showAddSheet() async {
    final choice = await showModalBottomSheet<_AddChoice>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.text_fields_rounded),
              title: const Text('Text story'),
              onTap: () => Navigator.pop(ctx, _AddChoice.text),
            ),
            ListTile(
              leading: const Icon(Icons.photo_rounded),
              title: const Text('Photo story'),
              onTap: () => Navigator.pop(ctx, _AddChoice.photo),
            ),
            ListTile(
              leading: const Icon(Icons.videocam_rounded),
              title: const Text('Video story'),
              onTap: () => Navigator.pop(ctx, _AddChoice.video),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final visibility = await _pickVisibility();
    if (visibility == null || !mounted) return;
    List<String> visibleTo = [];
    if (visibility == StoryVisibility.specific) {
      final picked = await _pickSpecificContacts();
      if (picked == null || !mounted) return;
      if (picked.isEmpty) {
        showInfoSnack(context, 'No contacts chosen — story not added.');
        return;
      }
      visibleTo = picked;
    }
    switch (choice) {
      case _AddChoice.text:
        await _addTextStory(visibility, visibleTo);
      case _AddChoice.photo:
        await _addMediaStory(
          ImageSource.gallery,
          StoryKind.photo,
          visibility,
          visibleTo,
        );
      case _AddChoice.video:
        await _addMediaStory(
          ImageSource.gallery,
          StoryKind.video,
          visibility,
          visibleTo,
        );
    }
  }

  Future<StoryVisibility?> _pickVisibility() {
    return showDialog<StoryVisibility>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Who can see it?'),
        children: StoryVisibility.values
            .map(
              (v) => SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, v),
                child: Text(switch (v) {
                  StoryVisibility.public => 'Public',
                  StoryVisibility.friends => 'Friends',
                  StoryVisibility.specific => 'Specific contacts',
                }),
              ),
            )
            .toList(),
      ),
    );
  }

  /// Pick specific contacts by username (checked live, like groups).
  Future<List<String>?> _pickSpecificContacts() async {
    final ctrl = TextEditingController();
    final chosen = <String>[];
    final result = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Specific contacts'),
        content: StatefulBuilder(
          builder: (ctx, setDialogState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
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
                        showInfoSnack(context, 'No user named @$u.');
                        return;
                      }
                      setDialogState(() {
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
                              setDialogState(() => chosen.remove(u)),
                        ),
                      )
                      .toList(),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, chosen),
            child: const Text('Done'),
          ),
        ],
      ),
    );
    return result;
  }

  Future<void> _addTextStory(
    StoryVisibility visibility,
    List<String> visibleTo,
  ) async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Text story'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 200,
          maxLines: 4,
          decoration: const InputDecoration(hintText: 'Write something…'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Post'),
          ),
        ],
      ),
    );
    if (text == null || text.isEmpty || !mounted) return;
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
        await _loadFeed();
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
    final updated = [entry, ..._stories];
    setState(() => _stories = updated);
    await _save(updated);
    if (mounted) {
      showInfoSnack(
        context,
        'Server unreachable — story saved on this phone only.',
      );
    }
  }

  Future<void> _addMediaStory(
    ImageSource source,
    StoryKind kind,
    StoryVisibility visibility,
    List<String> visibleTo,
  ) async {
    final picked = kind == StoryKind.video
        ? await ImagePicker().pickVideo(source: source)
        : await ImagePicker().pickImage(source: source);
    if (picked == null || !mounted) return;
    final bytes = await File(picked.path).readAsBytes();
    // Server first: chunked upload, then the story claims it.
    final token = _token;
    if (token != null) {
      try {
        final mediaKind = kind == StoryKind.video ? 'video' : 'image';
        final uploaded = await ApiClient().uploadMedia(
          token: token,
          kind: mediaKind,
          bytes: bytes,
        );
        final audience = await _audienceFor(visibility, visibleTo);
        await StoryService().createStory(
          token: token,
          kind: _serverKind(kind),
          visibility: _serverVisibility(visibility),
          visibleTo: audience,
          mediaId: uploaded.$1,
        );
        await _loadFeed();
        return;
      } catch (_) {}
    }
    // Local-only fallback (old behaviour).
    try {
      final dir = await getApplicationDocumentsDirectory();
      final storiesDir = Directory('${dir.path}/stories');
      await storiesDir.create(recursive: true);
      final ext = picked.path.split('.').last;
      final path =
          '${storiesDir.path}/story_${DateTime.now().millisecondsSinceEpoch}.$ext';
      await File(picked.path).copy(path);
      final entry = StoryEntry(
        id: 's${DateTime.now().millisecondsSinceEpoch}',
        filePath: path,
        createdAt: DateTime.now(),
        kind: kind,
        visibility: visibility,
        visibleTo: visibleTo,
      );
      final updated = [entry, ..._stories];
      setState(() => _stories = updated);
      await _save(updated);
      if (mounted) {
        showInfoSnack(
          context,
          'Server unreachable — story saved on this phone only.',
        );
      }
    } catch (e) {
      if (mounted) {
        showInfoSnack(context, 'Could not add story.');
      }
    }
  }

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
              colors: [Color(0xFF2C6BED), Color(0xFF00897B)],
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
              colors: [Color(0xFF2C6BED), Color(0xFF00897B)],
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
      StoryService()
          .storyMediaBytes(token, widget.story)
          .then((b) {
            if (mounted) setState(() => _bytes = Uint8List.fromList(b));
          })
          .catchError((_) {});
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
      ),
    );
  }
}

enum _AddChoice { text, photo, video }

class _StoryViewer extends StatefulWidget {
  const _StoryViewer({required this.entry, required this.onDelete});
  final StoryEntry entry;
  final VoidCallback onDelete;

  @override
  State<_StoryViewer> createState() => _StoryViewerState();
}

class _StoryViewerState extends State<_StoryViewer> {
  VideoPlayerController? _videoCtrl;
  bool _videoReady = false;

  @override
  void initState() {
    super.initState();
    if (widget.entry.kind == StoryKind.video) {
      _videoCtrl = VideoPlayerController.file(File(widget.entry.filePath))
        ..initialize().then((_) {
          if (mounted) {
            setState(() => _videoReady = true);
            _videoCtrl!.play();
          }
        });
    }
  }

  @override
  void dispose() {
    _videoCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.entry;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text('${s.timeLeft} · ${s.visibilityLabel}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded),
            tooltip: 'Delete story',
            onPressed: () {
              widget.onDelete();
              Navigator.pop(context);
            },
          ),
        ],
      ),
      body: Center(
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
                    onTap: () {
                      if (_videoCtrl!.value.isPlaying) {
                        _videoCtrl!.pause();
                      } else {
                        _videoCtrl!.play();
                      }
                      setState(() {});
                    },
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        AspectRatio(
                          aspectRatio: _videoCtrl!.value.aspectRatio,
                          child: VideoPlayer(_videoCtrl!),
                        ),
                        if (!_videoCtrl!.value.isPlaying)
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
                colors: [Color(0xFF2C6BED), Color(0xFF00897B)],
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

class _ServerStoryViewerState extends State<_ServerStoryViewer> {
  int _index = 0;
  Uint8List? _bytes;
  String? _tmpVideoPath;
  VideoPlayerController? _videoCtrl;
  bool _videoReady = false;
  bool _loading = true;

  ServerStory get _story => widget.author.stories[_index];
  String? get _token => AuthService.instance.token;

  @override
  void initState() {
    super.initState();
    _openCurrent();
  }

  Future<void> _openCurrent() async {
    final token = _token;
    final story = _story;
    setState(() {
      _loading = true;
      _bytes = null;
      _videoReady = false;
    });
    await _videoCtrl?.dispose();
    _videoCtrl = null;
    if (_tmpVideoPath != null) {
      try {
        await File(_tmpVideoPath!).delete();
      } catch (_) {}
      _tmpVideoPath = null;
    }
    if (token != null) {
      try {
        await StoryService().viewStory(token, story.id);
      } catch (_) {}
      if (story.kind == 'photo' || story.kind == 'video') {
        try {
          final b = await StoryService().storyMediaBytes(token, story);
          if (!mounted) return;
          if (story.kind == 'photo') {
            setState(() => _bytes = Uint8List.fromList(b));
          } else {
            final dir = await getTemporaryDirectory();
            final path = '${dir.path}/story_${story.id}.mp4';
            await File(path).writeAsBytes(b);
            _tmpVideoPath = path;
            final c = VideoPlayerController.file(File(path));
            _videoCtrl = c;
            await c.initialize();
            if (!mounted) return;
            setState(() => _videoReady = true);
            await c.play();
          }
        } catch (_) {}
      }
    }
    if (mounted) setState(() => _loading = false);
  }

  void _go(int delta) {
    final next = _index + delta;
    if (next < 0 || next >= widget.author.stories.length) return;
    setState(() => _index = next);
    _openCurrent();
  }

  Future<void> _showViewers() async {
    final token = _token;
    if (token == null) return;
    List<StoryViewer> viewers = [];
    try {
      viewers = await StoryService().viewers(token, _story.id);
    } catch (e) {
      if (mounted) showInfoSnack(context, 'Could not load viewers.');
      return;
    }
    if (!mounted) return;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                '${viewers.length} view${viewers.length == 1 ? '' : 's'}',
              ),
            ),
            if (viewers.isEmpty) const ListTile(title: Text('No views yet.')),
            for (final v in viewers)
              ListTile(
                leading: UserAvatar(
                  name: v.displayName,
                  color: Colors.teal,
                  imageUrl: v.hasAvatar
                      ? ApiClient().avatarUrl(v.username)
                      : null,
                ),
                title: Text(v.displayName),
                subtitle: Text('@${v.username}'),
              ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _videoCtrl?.dispose();
    if (_tmpVideoPath != null) {
      try {
        File(_tmpVideoPath!).delete();
      } catch (_) {}
    }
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
        title: Text(
          '${widget.author.displayName.isEmpty ? widget.author.username : widget.author.displayName}'
          ' · ${s.timeLeft} · ${s.visibilityLabel}'
          '${total > 1 ? '  (${_index + 1}/$total)' : ''}',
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
          if (widget.isMine)
            IconButton(
              icon: const Icon(Icons.visibility_rounded),
              tooltip: 'Viewers (${s.viewCount})',
              onPressed: _showViewers,
            ),
          if (widget.isMine)
            IconButton(
              icon: const Icon(Icons.delete_outline_rounded),
              tooltip: 'Delete story',
              onPressed: () async {
                await widget.onDelete(s);
                widget.onChanged();
                if (mounted) Navigator.pop(context);
              },
            ),
        ],
      ),
      body: Center(
        child: _loading
            ? const CircularProgressIndicator(color: Colors.white)
            : s.kind == 'text'
            ? Container(
                width: double.infinity,
                height: double.infinity,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Color(0xFF2C6BED), Color(0xFF00897B)],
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
                  ? const Text(
                      'Could not load this story.',
                      style: TextStyle(color: Colors.white),
                    )
                  : InteractiveViewer(
                      child: Image.memory(_bytes!, fit: BoxFit.contain),
                    ))
            : _videoReady && _videoCtrl != null
            ? GestureDetector(
                onTap: () {
                  if (_videoCtrl!.value.isPlaying) {
                    _videoCtrl!.pause();
                  } else {
                    _videoCtrl!.play();
                  }
                  setState(() {});
                },
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    AspectRatio(
                      aspectRatio: _videoCtrl!.value.aspectRatio,
                      child: VideoPlayer(_videoCtrl!),
                    ),
                    if (!_videoCtrl!.value.isPlaying)
                      const Icon(
                        Icons.play_circle_filled_rounded,
                        size: 64,
                        color: Colors.white70,
                      ),
                  ],
                ),
              )
            : const CircularProgressIndicator(color: Colors.white),
      ),
      bottomNavigationBar: widget.isMine
          ? Container(
              color: Colors.black,
              padding: const EdgeInsets.all(12),
              child: Text(
                '${s.viewCount} view${s.viewCount == 1 ? '' : 's'} — tap the eye icon to see who viewed',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
                textAlign: TextAlign.center,
              ),
            )
          : null,
    );
  }
}
