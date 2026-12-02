// Location: lib/services/media_downloader.dart
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'api_client.dart';
import 'auth_service.dart';
import 'chat_store.dart';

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

  static final Set<String> _inFlight = <String>{};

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
      status: m.status,
      clientMsgId: m.clientMsgId,
      readBy: m.readBy,
      viewOnce: m.viewOnce,
      viewOnceOpened: m.viewOnceOpened,
      waveform: m.waveform,
    );
  }

  /// Download [m]'s media (if any) and attach the local file to
  /// the stored row. Returns the message with filePath set, or
  /// null when there is nothing to download or the download
  /// failed (offline — the bubble keeps its "Tap to download"
  /// retry, and opening the chat retries). Never throws.
  static Future<ChatMessage?> downloadAndAttach(
    ChatMessage m, {
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final mediaId = m.mediaId;
    if (mediaId == null || mediaId.isEmpty) return null;
    try {
      if (m.filePath != null && await File(m.filePath!).exists()) return m;
      final dir = await _mediaDir();
      final path =
          '${dir.path}/in_${m.id.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')}.${_extFor(m)}';
      final file = File(path);
      if (await file.exists()) {
        final attached = _withPath(m, path, await file.length());
        await ChatStore.instance.upsert(m.chatId, attached);
        return attached;
      }
      if (_inFlight.contains(mediaId)) return null;
      final token = AuthService.instance.token;
      if (token == null) return null;
      _inFlight.add(mediaId);
      try {
        final bytes = await ApiClient().downloadMedia(
          token,
          mediaId,
          onProgress: onProgress,
        );
        await file.writeAsBytes(bytes);
        final attached = _withPath(m, path, bytes.length);
        await ChatStore.instance.upsert(m.chatId, attached);
        return attached;
      } catch (_) {
        return null;
      } finally {
        _inFlight.remove(mediaId);
      }
    } catch (_) {
      return null;
    }
  }
}
