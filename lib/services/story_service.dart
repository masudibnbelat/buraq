import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../config/api_config.dart';
import 'api_client.dart';

/// One story as the server returns it in GET /stories/feed.
/// `mediaUrl` is a path ("/stories/<id>/media") — fetch it with
/// [StoryService.storyMediaBytes], which sends the Bearer token
/// (Image.network cannot send auth headers, and the media endpoint
/// is NOT download-once, so it can be viewed by every allowed viewer).
class ServerStory {
  ServerStory({
    required this.id,
    required this.authorUsername,
    required this.authorDisplayName,
    required this.authorHasAvatar,
    required this.kind,
    required this.text,
    required this.mediaUrl,
    required this.createdAt,
    required this.expiresAt,
    required this.visibility,
    required this.viewCount,
    required this.viewedByMe,
  });

  factory ServerStory.fromJson(Map<String, dynamic> j) => ServerStory(
    id: j['id'] as String? ?? '',
    authorUsername: j['author_username'] as String? ?? '',
    authorDisplayName:
        (j['author_display_name'] as String?) ??
        (j['author_username'] as String? ?? ''),
    authorHasAvatar: j['author_has_avatar'] as bool? ?? false,
    kind: j['kind'] as String? ?? 'text',
    text: j['text'] as String? ?? '',
    mediaUrl: j['media_url'] as String? ?? '',
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      ((j['created_at'] as num?)?.toInt() ?? 0) * 1000,
    ),
    expiresAt: DateTime.fromMillisecondsSinceEpoch(
      ((j['expires_at'] as num?)?.toInt() ?? 0) * 1000,
    ),
    // Friends-only: a server story can never be 'public' any
    // more; an unknown value reads as Friends, never Public.
    visibility: j['visibility'] as String? ?? 'friends',
    viewCount: (j['view_count'] as num?)?.toInt() ?? 0,
    viewedByMe: j['viewed_by_me'] as bool? ?? false,
  );

  final String id;
  final String authorUsername;
  final String authorDisplayName;
  final bool authorHasAvatar;
  final String kind; // 'text' | 'photo' | 'video'
  final String text; // text stories only
  final String mediaUrl; // '' for text stories
  final DateTime createdAt;
  final DateTime expiresAt;
  final String visibility; // 'friends' | 'specific' (no public)
  final int viewCount;
  final bool viewedByMe;

  bool get isExpired => DateTime.now().isAfter(expiresAt);

  String get timeLeft {
    final left = expiresAt.difference(DateTime.now());
    if (left.isNegative) return 'Expired';
    if (left.inHours >= 1) return '${left.inHours}h left';
    return '${left.inMinutes}m left';
  }

  String get visibilityLabel => switch (visibility) {
    'specific' => 'Specific contacts',
    // Friends is the default — a 'public' value can never come
    // back from the server any more, and must never be shown.
    _ => 'Friends',
  };
}

/// One viewer of a story (author-only endpoint).
class StoryViewer {
  StoryViewer({
    required this.username,
    required this.displayName,
    required this.hasAvatar,
    required this.viewedAt,
  });

  factory StoryViewer.fromJson(Map<String, dynamic> j) => StoryViewer(
    username: j['username'] as String? ?? '',
    displayName:
        (j['display_name'] as String?) ?? (j['username'] as String? ?? ''),
    hasAvatar: j['has_avatar'] as bool? ?? false,
    viewedAt: DateTime.fromMillisecondsSinceEpoch(
      ((j['viewed_at'] as num?)?.toInt() ?? 0) * 1000,
    ),
  );

  final String username;
  final String displayName;
  final bool hasAvatar;
  final DateTime viewedAt;
}

/// Server-backed stories (Phase 2). The server enforces everything
/// that matters: 24h expiry (feed excludes expired, janitor deletes
/// them), and audience — FRIENDS ONLY: Friends = the author's
/// accepted-chat snapshot sent at post time (the server has no
/// friend graph; friend requests are local-only, so the client
/// expands Friends to its accepted list when posting), Specific =
/// exactly the usernames sent at post time. There is no Public
/// audience any more — the server rejects `visibility=public` on
/// create and never lists a public story to anyone but its author.
/// Only the selected audience can fetch or view a story.
///
/// Endpoints (server src/stories.rs — the coordinator must wire the
/// routes in main.rs; until the server is redeployed every call here
/// throws ApiException 404 and the stories screen falls back to its
/// local-only stories with an honest snack):
///   POST   /stories
///   GET    /stories/feed
///   POST   /stories/:id/view
///   GET    /stories/:id/viewers
///   GET    /stories/:id/media
///   DELETE /stories/:id (own stories only)
class StoryService {
  StoryService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Map<String, String> _auth(String token) => {
    'Content-Type': 'application/json',
    'Authorization': 'Bearer $token',
  };

  Future<List<ServerStory>> fetchFeed(String token) async {
    final data = await _get('/stories/feed', token);
    final list = data['stories'] as List? ?? [];
    return list
        .map((e) => ServerStory.fromJson(e as Map<String, dynamic>))
        .where((s) => s.id.isNotEmpty && !s.isExpired)
        .toList();
  }

  /// Post a story. For photo/video pass the [mediaId] from
  /// `ApiClient.uploadMedia` (kind image|video) — the server claims
  /// that upload into the story (it does NOT use the download-once
  /// /media/:id route, so every allowed viewer can watch it).
  /// [visibleTo] is the audience list: required for 'specific'
  /// (any count — 1, 5, 10, 20, arbitrary), and for 'friends' the
  /// caller's accepted-chat snapshot (see class doc).
  Future<ServerStory> createStory({
    required String token,
    required String kind,
    String text = '',
    required String visibility,
    List<String> visibleTo = const [],
    String? mediaId,
  }) async {
    final data = await _post(
      '/stories',
      {
        'kind': kind,
        'text': text,
        'visibility': visibility,
        'visible_to': visibleTo,
        if (mediaId != null) 'media_id': mediaId,
      },
      token: token,
      timeout: ApiConfig.longTimeout,
    );
    final story = data['story'] as Map<String, dynamic>? ?? data;
    return ServerStory.fromJson(story);
  }

  /// Record a view (idempotent — viewing twice counts once).
  Future<void> viewStory(String token, String storyId) async {
    await _post('/stories/$storyId/view', {}, token: token);
  }

  /// Viewer list — author only (server returns 403 for anyone else).
  Future<List<StoryViewer>> viewers(String token, String storyId) async {
    final data = await _get('/stories/$storyId/viewers', token);
    final list = data['viewers'] as List? ?? [];
    return list
        .map((e) => StoryViewer.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<void> deleteStory(String token, String storyId) async {
    try {
      final res = await _client
          .delete(
            Uri.parse('${ApiConfig.baseUrl}/stories/$storyId'),
            headers: _auth(token),
          )
          .timeout(ApiConfig.shortTimeout);
      _decode(res);
    } on ApiException {
      rethrow;
    } catch (_) {
      throw ApiException(
        'Could not reach the server.',
        kind: ApiErrorKind.network,
      );
    }
    // The story is gone — drop its cached media too.
    await clearCachedMedia(storyId);
  }

  // -- Media cache (v2.0.4, story viewer was unusably slow) --------
  //
  // Why this exists: the viewer used to download the FULL photo /
  // video bytes on every open, after first awaiting the view POST —
  // on the user's ~1 KB/s mobile data a photo took minutes (or hit
  // the 60s timeout and failed outright), so the viewer sat on a
  // black spinner and felt like it had no animation at all. The
  // feed bubbles already download the newest photo per author for
  // their thumbs — with a shared cache that download IS the
  // prefetch, and tapping the story opens from cache at once.
  //
  // Story media is immutable per id (a story is never edited), so
  // no freshness window is needed — same bytes for the id, forever.
  // Photos: memory (last 8, LRU) + disk. Videos: disk only (too
  // big for memory). Disk lives in the temp dir (`story_media/`),
  // so the OS may evict it — a miss just re-downloads. No new
  // dependency: only http + path_provider, both already in pubspec.
  // The cache is static because StoryService is constructed fresh
  // at every call site (thumb, viewer) — an instance field would
  // never be shared between them.

  /// Last 8 photo byte-arrays, insertion-ordered (oldest first).
  static final LinkedHashMap<String, Uint8List> _photoMem =
      LinkedHashMap<String, Uint8List>();
  static const _memMax = 8;

  /// Downloads in flight, by story id — the thumb and the viewer
  /// asking for the same story at the same time share one download
  /// instead of fetching the same bytes twice.
  static final Map<String, Future<Uint8List>> _inFlight = {};

  static String _safeId(String id) =>
      id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  static Future<File> _cacheFile(ServerStory story, String ext) async {
    final dir = await getTemporaryDirectory();
    return File('${dir.path}/story_media/${_safeId(story.id)}$ext');
  }

  static void _rememberPhoto(String id, Uint8List bytes) {
    _photoMem.remove(id);
    _photoMem[id] = bytes;
    while (_photoMem.length > _memMax) {
      _photoMem.remove(_photoMem.keys.first);
    }
  }

  /// At most two story downloads at once (v2.0.6): every grid
  /// thumb used to start a full-size download in parallel, so on
  /// slow mobile data they all fought for the same few KB/s and
  /// every one hit the timeout instead of any one finishing.
  static int _activeDownloads = 0;

  /// One network fetch, shared by concurrent callers for the same
  /// story id. The entry is dropped when it settles so a later
  /// retry (after a failure) can fetch again.
  static Future<Uint8List> _download(
    String token,
    ServerStory story, {
    void Function(double)? onProgress,
  }) {
    final existing = _inFlight[story.id];
    if (existing != null) return existing;
    // whenComplete runs on success AND failure, and the returned
    // future still carries the original value/error to its awaiters.
    final fut = _fetchBytesWithSlot(
      token,
      story,
      onProgress: onProgress,
    ).whenComplete(() => _inFlight.remove(story.id));
    _inFlight[story.id] = fut;
    return fut;
  }

  static Future<Uint8List> _fetchBytesWithSlot(
    String token,
    ServerStory story, {
    void Function(double)? onProgress,
  }) async {
    while (_activeDownloads >= 2) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    _activeDownloads++;
    try {
      return await _fetchBytes(token, story, onProgress: onProgress);
    } finally {
      _activeDownloads--;
    }
  }

  /// Streamed download (v2.0.6): `http.get` buffers the whole body
  /// and its 60 s timeout killed a 200–500 KB photo on the user's
  /// ~5 KB/s mobile data before it could finish — the viewer sat
  /// on "Loading…" and the thumb stayed a placeholder. Streaming
  /// reads chunk by chunk with a 180 s total cap and reports
  /// progress, so a slow download finishes instead of failing.
  static Future<Uint8List> _fetchBytes(
    String token,
    ServerStory story, {
    void Function(double)? onProgress,
  }) async {
    final url = story.mediaUrl.startsWith('http')
        ? story.mediaUrl
        : '${ApiConfig.baseUrl}${story.mediaUrl}';
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      req.headers['Authorization'] = 'Bearer $token';
      final res = await client.send(req).timeout(const Duration(seconds: 180));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw ApiException(
          'Could not load story media (${res.statusCode}).',
          kind: ApiErrorKind.serverError,
        );
      }
      final total = res.contentLength ?? -1;
      final bytes = <int>[];
      await for (final chunk in res.stream.timeout(
        const Duration(seconds: 180),
      )) {
        bytes.addAll(chunk);
        if (total > 0 && onProgress != null) {
          onProgress(bytes.length / total);
        }
      }
      // v2.0.5: an empty 200 must never be cached — the old code
      // stored 0-byte media, and every later open read that empty
      // file back as if the story had loaded.
      if (bytes.isEmpty) {
        throw ApiException(
          'Story media is empty on the server.',
          kind: ApiErrorKind.serverError,
        );
      }
      return Uint8List.fromList(bytes);
    } finally {
      client.close();
    }
  }

  /// Raw story media bytes (photo/video), authenticated. The server
  /// serves the story file, not the download-once media blob.
  /// Cached: memory + disk, so a story opened twice (or whose thumb
  /// already fetched it in the feed) loads at once, no download.
  Future<Uint8List> storyMediaBytes(
    String token,
    ServerStory story, {
    void Function(double)? onProgress,
  }) async {
    // Memory hit — only if it actually holds bytes (v2.0.5: an
    // empty entry poisons every open, see _fetchBytes).
    final mem = _photoMem[story.id];
    if (mem != null && mem.isNotEmpty) return mem;
    if (mem != null) _photoMem.remove(story.id);
    // Disk hit — same rule: a 0-byte file is a failed download
    // left behind, not a story. Delete it and re-download, so
    // Retry can actually help instead of re-reading the same
    // empty file forever.
    final file = await _cacheFile(story, '.bin');
    if (await file.exists()) {
      try {
        final bytes = await file.readAsBytes();
        if (bytes.isNotEmpty) {
          _rememberPhoto(story.id, bytes);
          return bytes;
        }
        await file.delete();
      } catch (_) {
        // Corrupt cache file — fall through to the network.
      }
    }
    // Network (shared with any in-flight fetch for this story).
    final bytes = await _download(token, story, onProgress: onProgress);
    _rememberPhoto(story.id, bytes);
    try {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    } catch (_) {}
    return bytes;
  }

  /// Thumbnail bytes for a photo story (v2.0.8, server 1.1.3):
  /// GET /stories/:id/thumb — the 360px JPEG the server makes at
  /// post time (~20-40 KB). The grid used to download the WHOLE
  /// photo per card, so on the user's ~3 KB/s mobile data every
  /// thumb spun forever. Memory-only cache (last 32) — a thumb is
  /// cheap to re-fetch. Throws ApiException on any failure
  /// (404 = no thumb yet) — callers fall back to the full media.
  static final LinkedHashMap<String, Uint8List> _thumbMem =
      LinkedHashMap<String, Uint8List>();
  static const _thumbMemMax = 32;

  Future<Uint8List> storyThumbBytes(String token, ServerStory story) async {
    final mem = _thumbMem[story.id];
    if (mem != null && mem.isNotEmpty) return mem;
    if (mem != null) _thumbMem.remove(story.id);
    final uri = Uri.parse('${ApiConfig.baseUrl}/stories/${story.id}/thumb');
    final client = http.Client();
    try {
      final req = http.Request('GET', uri);
      req.headers['Authorization'] = 'Bearer $token';
      final res = await client.send(req).timeout(const Duration(seconds: 60));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw ApiException(
          'No story thumbnail (${res.statusCode}).',
          kind: ApiErrorKind.serverError,
        );
      }
      final bytes = <int>[];
      await for (final chunk in res.stream.timeout(
        const Duration(seconds: 60),
      )) {
        bytes.addAll(chunk);
      }
      if (bytes.isEmpty) {
        throw ApiException(
          'Story thumbnail is empty on the server.',
          kind: ApiErrorKind.serverError,
        );
      }
      final out = Uint8List.fromList(bytes);
      _thumbMem.remove(story.id);
      _thumbMem[story.id] = out;
      while (_thumbMem.length > _thumbMemMax) {
        _thumbMem.remove(_thumbMem.keys.first);
      }
      return out;
    } finally {
      client.close();
    }
  }

  /// Cached video file for a story (temp `story_media/<id>.mp4`).
  /// The file is the cache: it is NOT deleted when the viewer
  /// closes, so reopening the story plays at once, no download.
  Future<File> storyMediaFile(
    String token,
    ServerStory story, {
    void Function(double)? onProgress,
  }) async {
    final file = await _cacheFile(story, '.mp4');
    if (await file.exists()) {
      // v2.0.5: a 0-byte .mp4 is a failed download, not a video —
      // VideoPlayer would spin on it forever. Delete + re-download.
      try {
        if (await file.length() > 0) return file;
        await file.delete();
      } catch (_) {}
    }
    final bytes = await _download(token, story, onProgress: onProgress);
    try {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    } catch (_) {}
    return file;
  }

  /// Drop one story's cached media (memory + disk). Called when the
  /// story is deleted; a no-op when nothing is cached.
  static Future<void> clearCachedMedia(String storyId) async {
    _photoMem.remove(storyId);
    _thumbMem.remove(storyId);
    try {
      final dir = await getTemporaryDirectory();
      for (final ext in ['.bin', '.mp4']) {
        final f = File('${dir.path}/story_media/${_safeId(storyId)}$ext');
        if (await f.exists()) await f.delete();
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>> _get(String path, String token) async {
    try {
      final res = await _client
          .get(Uri.parse('${ApiConfig.baseUrl}$path'), headers: _auth(token))
          .timeout(ApiConfig.shortTimeout);
      return _decode(res);
    } catch (e) {
      if (e is ApiException) rethrow;
      throw ApiException(
        'Could not reach the server.',
        kind: ApiErrorKind.network,
      );
    }
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    required String token,
    Duration timeout = ApiConfig.shortTimeout,
  }) async {
    try {
      final res = await _client
          .post(
            Uri.parse('${ApiConfig.baseUrl}$path'),
            headers: _auth(token),
            body: jsonEncode(body),
          )
          .timeout(timeout);
      return _decode(res);
    } catch (e) {
      if (e is ApiException) rethrow;
      throw ApiException(
        'Could not reach the server.',
        kind: ApiErrorKind.network,
      );
    }
  }

  Map<String, dynamic> _decode(http.Response res) {
    Map<String, dynamic> data = <String, dynamic>{};
    try {
      data = jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      data = <String, dynamic>{};
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return data;
    final message =
        data['error'] as String? ?? 'Server error (${res.statusCode}).';
    switch (res.statusCode) {
      case 401:
        throw ApiException(message, kind: ApiErrorKind.unauthorized);
      case 403:
        throw ApiException(message, kind: ApiErrorKind.serverError);
      case 404:
        throw ApiException(message, kind: ApiErrorKind.notFound);
      case 429:
        throw ApiException(message, kind: ApiErrorKind.rateLimited);
      default:
        throw ApiException(message, kind: ApiErrorKind.serverError);
    }
  }
}
