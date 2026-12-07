import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  /// Inverse of [fromJson] — for the offline feed cache (v2.7.1).
  Map<String, dynamic> toJson() => {
    'id': id,
    'author_username': authorUsername,
    'author_display_name': authorDisplayName,
    'author_has_avatar': authorHasAvatar,
    'kind': kind,
    'text': text,
    'media_url': mediaUrl,
    'created_at': createdAt.millisecondsSinceEpoch ~/ 1000,
    'expires_at': expiresAt.millisecondsSinceEpoch ~/ 1000,
    'visibility': visibility,
    'view_count': viewCount,
    'viewed_by_me': viewedByMe,
  };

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

  // -- Offline feed cache (v2.7.1) ----------------------------------
  //
  // The feed list itself is small JSON in SharedPreferences — the
  // media lives in the cache dir. Saved on every successful fetch;
  // read back when the server is unreachable, so the stories tab
  // still lists stories offline and tapping one plays from the
  // on-disk cache. Expired entries are dropped on read, so a
  // stale list can never show a dead story.

  static const _feedCacheKey = 'stories_feed_cache_v1';

  static Future<void> saveFeedCache(List<ServerStory> stories) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _feedCacheKey,
        jsonEncode(stories.map((s) => s.toJson()).toList()),
      );
    } catch (_) {
      // Cache is best-effort — a prefs failure must never break
      // the feed itself.
    }
  }

  static Future<List<ServerStory>> loadFeedCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_feedCacheKey);
      if (raw == null || raw.isEmpty) return <ServerStory>[];
      final list = jsonDecode(raw) as List;
      return list
          .map((e) => ServerStory.fromJson(e as Map<String, dynamic>))
          .where((s) => s.id.isNotEmpty && !s.isExpired)
          .toList();
    } catch (_) {
      return <ServerStory>[];
    }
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
  // big for memory). Disk lives in the app-private documents dir
  // (`story_media/`, v2.7.1 — it used to be the temp dir, which
  // the OS may evict; the documents dir survives until the app is
  // uninstalled, which is what offline stories need). It is
  // internal storage, never scanned by MediaStore, so no story
  // photo/video can ever appear in the gallery and no other app
  // can read it. No new dependency: only http + path_provider,
  // both already in pubspec. The cache is static because
  // StoryService is constructed fresh at every call site (thumb,
  // viewer) — an instance field would never be shared between them.

  /// Last 8 photo byte-arrays, insertion-ordered (oldest first).
  static final LinkedHashMap<String, Uint8List> _photoMem =
      LinkedHashMap<String, Uint8List>();
  static const _memMax = 8;

  /// Downloads in flight, by story id + file kind — the thumb and
  /// the viewer asking for the same story at the same time share
  /// one download instead of fetching the same bytes twice.
  static final Map<String, Future<File>> _inFlight = {};

  static String _safeId(String id) =>
      id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  /// App-private cache dir for story media (v2.7.1): the
  /// documents dir, NOT the temp dir and NEVER a gallery-visible
  /// location. Internal storage is never scanned by MediaStore.
  static Future<Directory> _cacheDir() async {
    final doc = await getApplicationDocumentsDirectory();
    return Directory('${doc.path}/story_media');
  }

  static Future<File> _cacheFile(ServerStory story, String ext) async {
    final dir = await _cacheDir();
    return File('${dir.path}/${_safeId(story.id)}$ext');
  }

  /// One-time move of the old temp-dir cache (v2.7.0 and earlier)
  /// into the documents-dir cache (v2.7.1). Runs once per process,
  /// best-effort, never throws — leftover temp files are simply
  /// abandoned to the OS eviction if the move fails.
  static bool _legacyCacheMigrated = false;

  static Future<void> _migrateLegacyCache() async {
    if (_legacyCacheMigrated) return;
    _legacyCacheMigrated = true;
    try {
      final tmp = await getTemporaryDirectory();
      final oldDir = Directory('${tmp.path}/story_media');
      if (!await oldDir.exists()) return;
      final newDir = await _cacheDir();
      await newDir.create(recursive: true);
      await for (final e in oldDir.list()) {
        if (e is! File) continue;
        final name = e.path.split('/').last;
        if (!name.endsWith('.bin') &&
            !name.endsWith('.mp4') &&
            !name.endsWith('.part')) {
          continue;
        }
        final dest = File('${newDir.path}/$name');
        try {
          if (await dest.exists()) {
            await e.delete();
          } else {
            await e.rename(dest.path);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Partial download for one story (v2.5.0): bytes already fetched
  /// survive a timeout, a closed viewer or a lost connection, so
  /// the next open resumes where the last one stopped instead of
  /// starting from byte 0. A story file is immutable per id, so a
  /// prefix can never go stale — only a 404/403/416 (media gone)
  /// drops it. Lives next to the finished cache files.
  static Future<File> _partFile(ServerStory story) =>
      _cacheFile(story, '.part');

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
  /// story id + kind. The entry is dropped when it settles so a
  /// later retry (after a failure) can fetch again — and a retry
  /// resumes from the kept partial file (see _fetchToFile).
  static Future<File> _downloadToFile(
    String token,
    ServerStory story,
    String finalExt, {
    void Function(double)? onProgress,
  }) {
    final key = '${story.id}$finalExt';
    final existing = _inFlight[key];
    if (existing != null) return existing;
    // whenComplete runs on success AND failure, and the returned
    // future still carries the original value/error to its awaiters.
    final fut = _fetchToFileWithSlot(
      token,
      story,
      finalExt,
      onProgress: onProgress,
    ).whenComplete(() => _inFlight.remove(key));
    _inFlight[key] = fut;
    return fut;
  }

  static Future<File> _fetchToFileWithSlot(
    String token,
    ServerStory story,
    String finalExt, {
    void Function(double)? onProgress,
  }) async {
    while (_activeDownloads >= 2) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    _activeDownloads++;
    try {
      return await _fetchToFile(token, story, finalExt, onProgress: onProgress);
    } finally {
      _activeDownloads--;
    }
  }

  /// Streamed download straight to a file (v2.5.0, replaces the
  /// v2.0.6 in-memory `_fetchBytes`):
  ///
  /// * RESUME — every chunk is appended to `<id>.part` as it
  ///   arrives, and the next attempt sends `Range: bytes=<part>-`
  ///   (server 1.1.8 answers 206 with `Content-Range`). The old
  ///   code threw the whole download away on the viewer's 180 s
  ///   timeout and started again from 0 — at ~3 KB/s a file over
  ///   ~540 KB (180 s × 3 KB/s) could NEVER finish: a 720p video
  ///   (2–5 MB) climbed to ~20% and timed out, forever. Now each
  ///   attempt adds ~540 KB and the progress % keeps climbing
  ///   across opens/retries instead of restarting.
  /// * NO WHOLE FILE IN RAM — the old code held the entire video
  ///   in a `List<int>` before writing it out; a video now streams
  ///   to disk chunk by chunk.
  /// * The 180 s cap is per chunk gap (a stalled stream still
  ///   fails), not a cap on the whole download any more — the
  ///   viewer still applies its own 180 s attempt timeout, but
  ///   that no longer loses progress.
  /// * An old server (pre-1.1.8) ignores Range and answers 200 —
  ///   the partial file is dropped and the download restarts from
  ///   0, exactly the old behaviour. A 416 (part longer than the
  ///   file) drops the part and retries once from 0.
  static Future<File> _fetchToFile(
    String token,
    ServerStory story,
    String finalExt, {
    void Function(double)? onProgress,
  }) async {
    final url = story.mediaUrl.startsWith('http')
        ? story.mediaUrl
        : '${ApiConfig.baseUrl}${story.mediaUrl}';
    final part = await _partFile(story);
    final finalFile = await _cacheFile(story, finalExt);
    await finalFile.parent.create(recursive: true);
    var resumeFrom = 0;
    try {
      if (await part.exists()) resumeFrom = await part.length();
    } catch (_) {
      resumeFrom = 0;
    }
    // One retry from scratch when the server says the saved range
    // is unsatisfiable (416) — the file changed under us.
    for (var attempt = 0; attempt < 2; attempt++) {
      final client = http.Client();
      RandomAccessFile? raf;
      try {
        final req = http.Request('GET', Uri.parse(url));
        req.headers['Authorization'] = 'Bearer $token';
        if (resumeFrom > 0) {
          req.headers['Range'] = 'bytes=$resumeFrom-';
        }
        final res = await client
            .send(req)
            .timeout(const Duration(seconds: 180));
        if (res.statusCode == 416) {
          try {
            await part.delete();
          } catch (_) {}
          resumeFrom = 0;
          continue;
        }
        if (res.statusCode < 200 || res.statusCode >= 300) {
          // Media gone / not shared with me: the saved prefix can
          // never complete — drop it so a later open retries clean.
          if (res.statusCode == 404 || res.statusCode == 403) {
            try {
              await part.delete();
            } catch (_) {}
          }
          throw ApiException(
            'Could not load story media (${res.statusCode}).',
            kind: ApiErrorKind.serverError,
          );
        }
        final resumed = res.statusCode == 206 && resumeFrom > 0;
        if (!resumed && resumeFrom > 0) {
          // Old server: Range ignored, full body coming — the old
          // prefix is not a prefix of this body, drop it.
          try {
            await part.delete();
          } catch (_) {}
          resumeFrom = 0;
        }
        var total = -1;
        final contentRange = res.headers['content-range'];
        if (contentRange != null) {
          final m = RegExp(
            r'bytes \d+-\d+/(\d+)',
          ).firstMatch(contentRange);
          if (m != null) total = int.tryParse(m.group(1)!) ?? -1;
        }
        if (total <= 0) {
          final len = res.contentLength ?? -1;
          total = len > 0 ? len + resumeFrom : -1;
        }
        var received = 0;
        raf = await part.open(mode: FileMode.append);
        // v2.5.3 — STOP WAITING ONCE ALL BYTES ARE HERE (user's
        // video, 2026-12-06 10:16: the viewer sat on
        // "Loading… 100%" for 7+ s and the photo never appeared):
        // the old code only left this loop when the response
        // stream CLOSED, but the progress had already hit 100% —
        // every expected byte arrived and the stream still had
        // not signalled done (proxy / keep-alive holding the
        // final terminator, or a slow last flush). The viewer
        // then waited the whole 180 s timeout although the file
        // was complete. Now the loop breaks as soon as
        // resumeFrom + received reaches the known total — the
        // byte count below still verifies the file before the
        // rename, so a short file can never pass as complete.
        // `print`, not debugPrint: release builds drop
        // debugPrint, and the next logcat must show which path
        // fired (broke-early vs stream-ended vs short).
        var brokeEarly = false;
        await for (final chunk in res.stream.timeout(
          const Duration(seconds: 180),
        )) {
          await raf.writeFrom(chunk);
          received += chunk.length;
          if (total > 0 && onProgress != null) {
            onProgress((resumeFrom + received) / total);
          }
          if (total > 0 && resumeFrom + received >= total) {
            brokeEarly = true;
            print(
              'Tabut story: ${story.id} got all $total bytes '
              '(resumed from $resumeFrom), stopping early — '
              'not waiting for the stream to close.',
            );
            break;
          }
        }
        if (!brokeEarly) {
          print(
            'Tabut story: ${story.id} stream ended after '
            '${resumeFrom + received} of $total bytes '
            '(resumed from $resumeFrom).',
          );
        }
        await raf.close();
        raf = null;
        final done = resumeFrom + received;
        // v2.0.5: an empty 200 must never be cached — the old code
        // stored 0-byte media, and every later open read that empty
        // file back as if the story had loaded.
        if (done == 0) {
          throw ApiException(
            'Story media is empty on the server.',
            kind: ApiErrorKind.serverError,
          );
        }
        if (total > 0 && done != total) {
          // Stream ended short (connection cut mid-body): the part
          // file keeps what arrived, the next open resumes it.
          throw ApiException(
            'Story download stopped early — tap Retry to continue.',
            kind: ApiErrorKind.network,
          );
        }
        try {
          if (await finalFile.exists()) await finalFile.delete();
          await part.rename(finalFile.path);
        } catch (_) {
          // Rename failed (odd filesystem) — copy instead.
          try {
            await part.copy(finalFile.path);
            await part.delete();
          } catch (_) {}
        }
        return finalFile;
      } finally {
        try {
          await raf?.close();
        } catch (_) {}
        client.close();
      }
    }
    throw ApiException(
      'Could not load story media.',
      kind: ApiErrorKind.serverError,
    );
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
    // empty entry poisons every open, see _fetchToFile).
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
    // Downloads straight to the cache file; photos are small
    // enough to read back into memory afterwards.
    final downloaded = await _downloadToFile(
      token,
      story,
      '.bin',
      onProgress: onProgress,
    );
    final bytes = await downloaded.readAsBytes();
    _rememberPhoto(story.id, bytes);
    return bytes;
  }

  /// Bytes of a photo story straight from disk, no network and no
  /// shared in-flight future (v2.5.5): the viewer watchdog's
  /// rescue path. The final cache file when the download renamed
  /// it, else the part file — at 100% progress the part file
  /// already holds every byte, so a future stuck after the last
  /// chunk must never keep the photo hidden. Null when neither
  /// file holds usable bytes.
  static Future<Uint8List?> cachedOrPartialPhotoBytes(
    ServerStory story,
  ) async {
    final finalFile = await _cacheFile(story, '.bin');
    try {
      if (await finalFile.exists()) {
        final bytes = await finalFile.readAsBytes();
        if (bytes.isNotEmpty) return bytes;
      }
    } catch (_) {}
    final part = await _partFile(story);
    try {
      if (await part.exists()) {
        final bytes = await part.readAsBytes();
        if (bytes.isNotEmpty) return bytes;
      }
    } catch (_) {}
    return null;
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

  /// Cached video file for a story (app-private `story_media/<id>.mp4`).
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
    // v2.5.0: _download (in-memory bytes) is gone — _downloadToFile
    // streams straight to this .mp4 cache file, resuming from the
    // kept .part on a retry (see _fetchToFile).
    return _downloadToFile(token, story, '.mp4', onProgress: onProgress);
  }

  // -- Background prefetch (v2.7.1) --------------------------------
  //
  // The user asked for GitHub-app-download behaviour: as soon as
  // the app opens, every story — friends' and their own — downloads
  // in the background into app-private storage, so tapping any
  // story opens instantly, every time, even offline, even after
  // the app was killed and reopened. The prefetch lives in this
  // service, not in any widget's State, so it keeps running when
  // the user navigates away from the stories screen.
  //
  // Rules: photos first, then videos (feed order inside each
  // kind) — photos are small and the common tap target; a big
  // video must never sit in front of them. Strictly sequential —
  // one download at a time, so an interactive viewer download
  // always has a free slot (the global cap is 2, see
  // _fetchToFileWithSlot) and the prefetch can never starve a
  // tap. A story already being prefetched shares its in-flight
  // future with the viewer (see _downloadToFile), so tapping it
  // mid-prefetch costs no second download. Each item is
  // best-effort: a failure is swallowed, the viewer downloads
  // that item on demand as today, and no prefetch error is ever
  // shown to the user. No setting, no toggle, no Wi-Fi-only mode.

  /// Prefetch run guard — the app-open trigger, the feed refresh
  /// and the stories tab can all ask at once; one run serves them
  /// all, and a second call while a run is live just waits for it.
  static Future<void>? _prefetchRun;

  /// Prefetch every story in the current feed. Fetches the feed
  /// itself; offline (or server unreachable) it just returns —
  // the media already cached stays playable, and the next feed
  // load retries.
  static Future<void> prefetchFeedStories(String token) async {
    await _migrateLegacyCache();
    List<ServerStory> stories;
    try {
      stories = await StoryService().fetchFeed(token);
    } catch (_) {
      return;
    }
    await prefetchStories(token, stories);
  }

  /// Prefetch the media of [stories]. Safe to call repeatedly —
  /// cached items are skipped, and a run already in progress is
  /// shared instead of started twice.
  static Future<void> prefetchStories(String token, List<ServerStory> stories) {
    final existing = _prefetchRun;
    if (existing != null) return existing;
    final run = _prefetchStories(token, stories);
    _prefetchRun = run;
    unawaited(
      run.whenComplete(() {
        if (identical(_prefetchRun, run)) _prefetchRun = null;
      }),
    );
    return run;
  }

  static Future<void> _prefetchStories(
    String token,
    List<ServerStory> stories,
  ) async {
    final wanted = stories
        .where((s) => !s.isExpired && s.kind != 'text' && s.id.isNotEmpty)
        .toList();
    final photos = wanted.where((s) => s.kind == 'photo').toList();
    final videos = wanted.where((s) => s.kind == 'video').toList();
    for (final s in [...photos, ...videos]) {
      try {
        if (await _isCached(s)) continue;
        await _downloadToFile(token, s, s.kind == 'video' ? '.mp4' : '.bin');
      } catch (_) {
        // Swallowed by design — one failed item never stops the
        // rest, and the viewer downloads it on demand.
      }
    }
    // Lazily drop cached media for stories that are gone (expired
    // or no longer in the feed) so the cache does not grow forever.
    await _evictStaleCache(wanted.map((s) => s.id).toSet());
  }

  /// True when the finished cache file for [story] exists and
  /// holds bytes (a 0-byte file is a failed download, not a story).
  /// A partial download does NOT count as cached — prefetching it
  /// resumes from the kept .part file instead of skipping it.
  static Future<bool> _isCached(ServerStory story) async {
    final ext = story.kind == 'video' ? '.mp4' : '.bin';
    try {
      final file = await _cacheFile(story, ext);
      return await file.exists() && await file.length() > 0;
    } catch (_) {
      return false;
    }
  }

  /// Seed the cache with a story just posted from this phone: the
  /// uploaded bytes already sit in a local file, so copying them
  /// into the cache means the own story opens instantly from the
  /// local file instead of re-downloading its own upload. No-op
  /// for text stories and for missing files; never throws.
  static Future<void> seedCachedMedia(ServerStory story, File localFile) async {
    if (story.kind == 'text') return;
    try {
      if (!await localFile.exists()) return;
      final ext = story.kind == 'video' ? '.mp4' : '.bin';
      final dest = await _cacheFile(story, ext);
      await dest.parent.create(recursive: true);
      await localFile.copy(dest.path);
      if (story.kind == 'photo') {
        final bytes = await dest.readAsBytes();
        if (bytes.isNotEmpty) _rememberPhoto(story.id, bytes);
      }
      print('Tabut story: seeded cache for own story ${story.id}');
    } catch (_) {}
  }

  /// Delete cached media whose story is not in [liveIds]. In-flight
  /// downloads are never touched. Only .bin/.mp4/.part files are
  /// considered — anything else in the dir is left alone.
  static Future<void> _evictStaleCache(Set<String> liveIds) async {
    try {
      final dir = await _cacheDir();
      if (!await dir.exists()) return;
      final liveSafe = liveIds.map(_safeId).toSet();
      final inFlightIds = _inFlight.keys
          .map((k) => k.replaceAll(RegExp(r'\.(bin|mp4)$'), ''))
          .toSet();
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final name = e.path.split('/').last;
        final m = RegExp(r'^(.+)\.(bin|mp4|part)$').firstMatch(name);
        if (m == null) continue;
        final id = m.group(1)!;
        if (liveSafe.contains(id) || inFlightIds.contains(id)) continue;
        try {
          await e.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Drop one story's cached media (memory + disk). Called when the
  /// story is deleted; a no-op when nothing is cached. The .part
  /// file is deliberately NOT deleted here — a viewer load failure
  /// calls this so Retry re-downloads, and the kept prefix is what
  /// makes the retry resume instead of restarting from byte 0.
  static Future<void> clearCachedMedia(String storyId) async {
    _photoMem.remove(storyId);
    _thumbMem.remove(storyId);
    final safe = _safeId(storyId);
    try {
      final dir = await _cacheDir();
      for (final ext in ['.bin', '.mp4']) {
        final f = File('${dir.path}/$safe$ext');
        if (await f.exists()) await f.delete();
      }
    } catch (_) {}
    // Legacy temp-dir copies (v2.7.0 and earlier) — same treatment.
    try {
      final tmp = await getTemporaryDirectory();
      for (final ext in ['.bin', '.mp4']) {
        final f = File('${tmp.path}/story_media/$safe$ext');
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
