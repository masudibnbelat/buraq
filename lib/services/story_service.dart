import 'dart:convert';

import 'package:http/http.dart' as http;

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
  }

  /// Raw story media bytes (photo/video), authenticated. The server
  /// serves the story file, not the download-once media blob.
  Future<List<int>> storyMediaBytes(String token, ServerStory story) async {
    final url = story.mediaUrl.startsWith('http')
        ? story.mediaUrl
        : '${ApiConfig.baseUrl}${story.mediaUrl}';
    final res = await _client
        .get(Uri.parse(url), headers: _auth(token))
        .timeout(ApiConfig.longTimeout);
    if (res.statusCode >= 200 && res.statusCode < 300) return res.bodyBytes;
    throw ApiException(
      'Could not load story media (${res.statusCode}).',
      kind: ApiErrorKind.serverError,
    );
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
