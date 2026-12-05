// Location: lib/services/avatar_cache.dart
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'api_client.dart';
import 'e2ee_service.dart';
import 'local_db.dart';
import 'photo_key_service.dart';

/// Offline inbox avatars (v1.1.27, fixed v1.4.12): a contact's photo,
/// once downloaded from the server, is saved as a file on this phone
/// (app documents `avatars/<username>_<ms>.jpg|png`) and its path is
/// recorded in the SQLite profiles table. The inbox then shows the
/// SAVED file — no internet needed. No new dependency: only
/// http + path_provider, both already in pubspec.
///
/// v1.4.12 — why the OLD photo kept showing (root causes):
/// * [refresh] skipped the download whenever a file existed and the
///   profile row was refreshed within the last HOUR, so a contact
///   who changed their photo kept showing the old one for up to an
///   hour (and the profile row's `updated_at` was refreshed by
///   [setProfileAvatar] itself, so the hour window re-armed on
///   every download).
/// * The file was always written to the SAME path
///   (`<username>.jpg`), and Flutter's image cache is keyed by
///   that path — overwriting the bytes never invalidated the
///   cached image, so even a fresh download showed the old photo
///   until the app was killed.
/// Fixes: the skip window is now 5 minutes (not 1 hour); every
/// re-download writes a NEW timestamped filename and deletes the
/// old files for that user, so the FileImage cache key changes and
/// the new photo shows at once; [refresh] takes `force: true`,
/// used on socket connect / Home resume, so a photo changed while
/// this phone was offline is picked up as soon as it is back.
///
/// Flow:
/// * Online, profile says has_avatar -> [refresh] downloads the
///   photo and saves it (skipped only when a file already exists
///   and was downloaded within the last 5 minutes, unless forced).
/// * Offline -> [localPath] returns the saved file, and the inbox
///   shows it through UserAvatar's FileImage. No file yet (or the
///   contact has no photo) -> the initial letter, as before.
/// * The other side deletes / changes their photo -> the next
///   profile refresh re-downloads it; a deleted photo deletes the
///   local file too.
/// * Nothing here ever throws: any failure returns the existing
///   saved file if there is one, else null.
class AvatarCache {
  AvatarCache._();
  static final AvatarCache instance = AvatarCache._();

  static const _exts = <String>['jpg', 'png', 'webp'];

  /// Freshness window for a saved photo (was 1 hour — that is why
  /// a changed photo kept showing the old one for so long).
  static const _freshWindow = Duration(minutes: 5);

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
    // DB points at a file that is gone (e.g. an old fixed-name
    // file deleted by the v1.4.12 rotation): look for any saved
    // file for this user before giving up.
    try {
      final dir = await _dir();
      final safe = _safe(username);
      for (final ext in _exts) {
        for (final f
            in await dir.list().where((e) => e is File).cast<File>().toList()) {
          final name = f.path.split('/').last;
          if (name.startsWith('${safe}_') && name.endsWith('.$ext')) {
            return f.path;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Make sure the saved photo for [username] is fresh.
  /// Returns the local file path, or null when they have no photo
  /// (any local file is deleted in that case). Set [force] on
  /// socket connect / resume so a photo changed while offline is
  /// picked up at once instead of waiting out the fresh window.
  ///
  /// Photo E2EE (v2.3.0): the server stores ciphertext for
  /// encrypted photos ("TPE1" magic, `application/octet-stream`).
  /// The bytes are decrypted here with the profile key and the
  /// PLAINTEXT photo is saved (the phone's storage is trusted,
  /// like chat media). When the key is missing, the ciphertext is
  /// stashed as `<user>.pending` and the owner is asked for the
  /// key — the photo appears when the key arrives (PhotoKeyService
  /// bumps keysVersion, the widgets rebuild, and [refresh] runs
  /// again and decrypts the pending file without re-downloading).
  /// Plaintext photos (old uploads, old app versions) load
  /// exactly as before.
  Future<String?> refresh(
    String username,
    bool hasAvatar, {
    bool force = false,
  }) async {
    if (username.isEmpty) return null;
    final safe = _safe(username);
    if (!hasAvatar) {
      // Photo gone: delete the saved file(s) + the DB record.
      try {
        final dir = await _dir();
        for (final f in await dir.list().toList()) {
          final name = f.path.split('/').last;
          if (f is File &&
              (name == '$safe.jpg' ||
                  name == '$safe.png' ||
                  name == '$safe.webp' ||
                  name == '$safe.pending' ||
                  name.startsWith('${safe}_'))) {
            await f.delete();
          }
        }
      } catch (_) {}
      try {
        await LocalDb.instance.clearProfileAvatar(username);
      } catch (_) {}
      return null;
    }
    // Fresh enough already? A saved file downloaded within the
    // last 5 minutes means no download is needed — unless forced.
    final existing = await localPath(username);
    if (existing != null && !force) {
      try {
        final profile = await LocalDb.instance.getProfileCached(username);
        if (profile != null &&
            DateTime.now().difference(profile.updatedAt) < _freshWindow) {
          return existing;
        }
      } catch (_) {}
    }
    final dir = await _dir();
    final pending = File('${dir.path}/$safe.pending');
    // A pending ciphertext from an earlier download (key was
    // missing then) decrypts without re-downloading.
    try {
      if (await pending.exists()) {
        final key = await E2eeService.instance.profileKeyFor(username);
        if (key != null) {
          try {
            final plain = await E2eeService.decryptPhotoBytes(
              await pending.readAsBytes(),
              key,
            );
            final path = await _savePlaintext(username, safe, plain);
            if (path != null) {
              try {
                await pending.delete();
              } catch (_) {}
              return path;
            }
          } catch (_) {
            // Corrupt pending file — fall through to a download.
          }
        }
      }
    } catch (_) {}
    // Download the photo (public endpoint, no auth needed).
    try {
      final res = await http
          .get(Uri.parse(ApiClient().avatarUrl(username)))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return existing;
      List<int> bytes = res.bodyBytes;
      if (E2eeService.isEncryptedPhoto(bytes)) {
        final key = await E2eeService.instance.profileKeyFor(username);
        if (key == null) {
          // No key yet — stash the ciphertext and ask the owner.
          try {
            await pending.writeAsBytes(bytes);
          } catch (_) {}
          PhotoKeyService.instance.requestProfileKey(username);
          return existing;
        }
        try {
          bytes = await E2eeService.decryptPhotoBytes(bytes, key);
        } catch (_) {
          return existing;
        }
      }
      final path = await _savePlaintext(username, safe, bytes);
      if (path == null) return existing;
      try {
        await pending.delete();
      } catch (_) {}
      return path;
    } catch (_) {
      // Offline / server asleep / bad bytes: keep the old file.
      return existing;
    }
  }

  /// Save PLAINTEXT photo [bytes] as a new timestamped file and
  /// record it in the profiles table. Returns the path, or null
  /// when the bytes are not a JPEG/PNG/WebP image at all. A new
  /// filename on every download (v1.4.12): Flutter's image cache
  /// is keyed by file path, so reusing the same path kept showing
  /// the old photo even after a fresh download.
  Future<String?> _savePlaintext(
    String username,
    String safe,
    List<int> bytes,
  ) async {
    final ext = E2eeService.imageExtForBytes(bytes);
    if (ext == null) return null;
    try {
      final dir = await _dir();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final file = File('${dir.path}/${safe}_$stamp.$ext');
      await file.writeAsBytes(bytes);
      // Drop every older file for this user (any extension, plus
      // the pre-v1.4.12 fixed `<username>.<ext>` name).
      for (final f in await dir.list().toList()) {
        if (f is File && f.path != file.path) {
          final name = f.path.split('/').last;
          if (name == '$safe.jpg' ||
              name == '$safe.png' ||
              name == '$safe.webp' ||
              name.startsWith('${safe}_')) {
            try {
              await f.delete();
            } catch (_) {}
          }
        }
      }
      await LocalDb.instance.setProfileAvatar(username, file.path);
      return file.path;
    } catch (_) {
      return null;
    }
  }
}
