import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'api_client.dart';
import 'local_db.dart';

/// Offline inbox avatars (v1.1.27): a contact's photo, once
/// downloaded from the server, is saved as a file on this phone
/// (app documents `avatars/<username>.jpg|png`) and its path is
/// recorded in the SQLite profiles table. The inbox then shows
/// the SAVED file — no internet needed. No new dependency: only
/// http + path_provider, both already in pubspec.
///
/// Flow:
/// * Online, profile says has_avatar -> [refresh] downloads the
///   photo (skipped when a file already exists and the cached
///   profile is less than 1 hour old) and saves it.
/// * Offline -> [localPath] returns the saved file, and the inbox
///   shows it through UserAvatar's FileImage. No file yet (or the
///   contact has no photo) -> the initial letter, as before.
/// * The other side deletes / changes their photo -> the next
///   profile refresh (hourly at most) re-downloads it; a deleted
///   photo deletes the local file too.
/// * Nothing here ever throws: any failure returns the existing
///   saved file if there is one, else null.
class AvatarCache {
  AvatarCache._();
  static final AvatarCache instance = AvatarCache._();

  static const _exts = <String>['jpg', 'png', 'webp'];

  String _safe(String username) =>
      username.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  Future<Directory> _dir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/avatars');
    await dir.create(recursive: true);
    return dir;
  }

  /// Saved photo path for [username], or null when no file is
  /// actually on disk (stale DB rows never show a broken image).
  Future<String?> localPath(String username) async {
    if (username.isEmpty) return null;
    final p = await LocalDb.instance.getProfileCached(username);
    final path = p?.avatarPath;
    if (path == null || path.isEmpty) return null;
    try {
      if (await File(path).exists()) return path;
    } catch (_) {}
    return null;
  }

  /// Make sure the saved photo for [username] is fresh.
  /// Returns the local file path, or null when they have no photo
  /// (any local file is deleted in that case).
  Future<String?> refresh(String username, bool hasAvatar) async {
    if (username.isEmpty) return null;
    final safe = _safe(username);
    if (!hasAvatar) {
      // Photo gone: delete the saved file(s) + the DB record.
      try {
        final dir = await _dir();
        for (final ext in _exts) {
          final f = File('${dir.path}/$safe.$ext');
          if (await f.exists()) await f.delete();
        }
      } catch (_) {}
      try {
        await LocalDb.instance.clearProfileAvatar(username);
      } catch (_) {}
      return null;
    }
    // Fresh enough already? A saved file + a profile refreshed
    // within the last hour means no download is needed.
    final existing = await localPath(username);
    if (existing != null) {
      try {
        final profile = await LocalDb.instance.getProfileCached(username);
        if (profile != null &&
            DateTime.now().difference(profile.updatedAt) <
                const Duration(hours: 1)) {
          return existing;
        }
      } catch (_) {}
    }
    // Download the photo (public endpoint, no auth needed).
    try {
      final res = await http
          .get(Uri.parse(ApiClient().avatarUrl(username)))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return existing;
      final contentType = res.headers['content-type'] ?? '';
      if (!contentType.startsWith('image/')) return existing;
      final ext = contentType.contains('png')
          ? 'png'
          : contentType.contains('webp')
          ? 'webp'
          : 'jpg';
      final dir = await _dir();
      final file = File('${dir.path}/$safe.$ext');
      await file.writeAsBytes(res.bodyBytes);
      // Drop a stale file of another extension, if any.
      for (final other in _exts) {
        if (other == ext) continue;
        try {
          final f = File('${dir.path}/$safe.$other');
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      await LocalDb.instance.setProfileAvatar(username, file.path);
      return file.path;
    } catch (_) {
      // Offline / server asleep / bad bytes: keep the old file.
      return existing;
    }
  }
}
