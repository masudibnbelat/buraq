// Location: lib/services/media_downloader.dart
import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'api_client.dart';
import 'auth_service.dart';
import 'chat_store.dart';
import 'e2ee_service.dart';

/// Offline-first media (v1.1.35): every received picture / video /
/// voice / document is downloaded the moment it arrives and stored
/// on this phone (`documents/media/in_<message-id>.<ext>`), with the
/// local path saved in SQLite. Chat bubbles already render ONLY
/// from local files (Image.file / VideoPlayer.file) — there is no
/// network image path in the renderers — so a message whose file
/// was downloaded on arrival shows fully OFFLINE, and nothing is
/// lost waiting for the user to open the chat.
///
/// The server deletes its copy after the FIRST download, so the
/// download must happen once and must not be repeated: the file
/// path is deterministic per message id, an already-saved file is
/// attached without any network, and a download already running
/// for the same mediaId is never started twice (Home and an open
/// ChatScreen both trigger downloads for the same message).
class MediaDownloader {
  MediaDownloader._();

  /// Downloads already running, by mediaId. Concurrent callers
  /// (Home + an open ChatScreen) AWAIT the same future instead of
  /// getting null (v1.4.37): the old `_inFlight.contains → return
  /// null` made the second caller report "Could not download" and
  /// give up while the first download was still running — and the
  /// open chat never heard that it finished, so the bubble stayed
  /// on "Tap to download" until the chat was reopened.
  static final Map<String, Future<(ChatMessage?, bool)>> _inFlight = {};

  /// Auto-download is ALWAYS ON by design (v1.6.0): there is no
  /// setting and no OFF state — every received photo / video /
  /// voice / document downloads the moment it arrives, on Wi-Fi
  /// and mobile data alike, so "Tap to download" never appears
  /// as the normal state. Files land ONLY in private app storage
  /// (getApplicationDocumentsDirectory()/media, see _mediaDir)
  /// and NEVER in the gallery; gallery export happens ONLY via
  /// the manual Save action (Gal.putImage/putVideo in
  /// image_viewer.dart, Gal.putImageBytes in avatar_viewer.dart).
  /// Kept as an async method (same signature) so the existing
  /// callers in Home/ChatScreen keep compiling unchanged.
  static Future<bool> shouldAutoDownload() async => true;

  static String _extFor(ChatMessage m) {
    return switch (m.mediaKind) {
      'image' => 'jpg',
      'video' => 'mp4',
      'voice' => 'm4a',
      'document' =>
        (m.fileName ?? 'file').contains('.')
            ? (m.fileName!.split('.').last)
            : 'bin',
      _ => 'bin',
    };
  }

  static Future<Directory> _mediaDir() async {
    final dir = await getApplicationDocumentsDirectory();
    final mediaDir = Directory('${dir.path}/media');
    await mediaDir.create(recursive: true);
    return mediaDir;
  }

  static ChatMessage _withPath(ChatMessage m, String path, int size) {
    // Every field is preserved — dropping them here used to reset
    // a downloaded voice to 0:00 and strip view-once/waveform
    // (same lesson as ChatScreen._downloadIncoming).
    return ChatMessage(
      id: m.id,
      chatId: m.chatId,
      text: m.text,
      isMine: m.isMine,
      time: m.time,
      kind: m.kind,
      edited: m.edited,
      isRead: m.isRead,
      isSending: m.isSending,
      isScheduled: m.isScheduled,
      scheduledFor: m.scheduledFor,
      replyTo: m.replyTo,
      replySenderName: m.replySenderName,
      replySenderIsMine: m.replySenderIsMine,
      replyKind: m.replyKind,
      replyId: m.replyId,
      durationSec: m.durationSec,
      playbackSpeed: m.playbackSpeed,
      reactions: m.reactions,
      filePath: path,
      fileName: m.fileName,
      fileSizeBytes: size,
      mediaId: m.mediaId,
      mediaKind: m.mediaKind,
      mediaUnavailable: false,
      status: m.status,
      clientMsgId: m.clientMsgId,
      readBy: m.readBy,
      viewOnce: m.viewOnce,
      viewOnceOpened: m.viewOnceOpened,
      waveform: m.waveform,
      // E2EE (v2.0.9/2.1.0): the lock must survive the download —
      // dropping these used to strip the lock (and the media key)
      // from a downloaded message, so a forward of it could never
      // re-encrypt the file.
      encrypted: m.encrypted,
      decryptFailed: m.decryptFailed,
      mediaKey: m.mediaKey,
      mediaDecryptFailed: m.mediaDecryptFailed,
    );
  }

  /// Download [m]'s media (if any) and attach the local file to
  /// the stored row. Returns (message with filePath set, gone):
  /// `gone` is true only when the server answered 404 — the file
  /// is gone for good (Render redeploy wiped it before it was
  /// ever downloaded, or the 7-day media TTL passed), so the
  /// caller marks it unavailable instead of retrying forever.
  /// Returns (null, false) when there is nothing to download or
  /// the download failed transiently (offline — the bubble keeps
  /// a retry, and opening the chat retries). Concurrent callers
  /// for the same mediaId share one download. Never throws.
  static Future<(ChatMessage?, bool)> downloadAndAttach(
    ChatMessage m, {
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final mediaId = m.mediaId;
    if (mediaId == null || mediaId.isEmpty) return (null, false);
    final existing = _inFlight[mediaId];
    if (existing != null) return existing;
    final future = _downloadAndAttach(m, onProgress: onProgress);
    _inFlight[mediaId] = future;
    try {
      return await future;
    } finally {
      _inFlight.remove(mediaId);
    }
  }

  static Future<(ChatMessage?, bool)> _downloadAndAttach(
    ChatMessage m, {
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final mediaId = m.mediaId!;
    // E2EE media (v2.1.0): the file is ciphertext but its key
    // could not be decrypted — downloading would burn the server's
    // download-once copy for nothing. Never download; the bubble
    // shows "couldn't decrypt" instead.
    if (m.mediaDecryptFailed) return (null, false);
    try {
      if (m.filePath != null && await File(m.filePath!).exists()) {
        return (m, false);
      }
      final dir = await _mediaDir();
      final path =
          '${dir.path}/in_${m.id.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')}.${_extFor(m)}';
      final file = File(path);
      if (await file.exists()) {
        final attached = _withPath(m, path, await file.length());
        await ChatStore.instance.upsert(m.chatId, attached);
        return (attached, false);
      }
      final token = AuthService.instance.token;
      if (token == null) return (null, false);
      try {
        final bytes = await ApiClient().downloadMedia(
          token,
          mediaId,
          onProgress: onProgress,
        );
        // E2EE media (v2.1.0): the bytes on the server are
        // ciphertext — decrypt with this message's media key
        // before saving, so the local file is plaintext like
        // any other download. A failed decrypt means the bytes
        // were tampered with: do NOT save them (a saved
        // ciphertext file would render as a broken image and
        // look like a download bug).
        final clear = m.mediaKey == null
            ? bytes
            : await E2eeService.decryptMediaBytes(bytes, m.mediaKey!);
        await file.writeAsBytes(clear);
        final attached = _withPath(m, path, clear.length);
        await ChatStore.instance.upsert(m.chatId, attached);
        return (attached, false);
      } catch (e) {
        // 404 = the server copy is gone for good (see the doc on
        // downloadAndAttach) — retrying it forever is the dead
        // "Tap to download" the user filmed. Anything else is a
        // transient failure and stays retryable. Persist the flag
        // here too, so chats that are NOT open (Home's download)
        // also stop offering the dead button on next open.
        if (e.toString().contains('(404)')) {
          m.mediaUnavailable = true;
          try {
            await ChatStore.instance.upsert(m.chatId, m);
          } catch (_) {}
          return (null, true);
        }
        return (null, false);
      }
    } catch (_) {
      return (null, false);
    }
  }
}
