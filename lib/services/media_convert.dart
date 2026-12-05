// Location: lib/services/media_convert.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:video_compress/video_compress.dart';

/// ONE shared upload converter (v1.6.4): every image that leaves
/// the phone becomes WebP and every video becomes MP4 (H.264 +
/// AAC) BEFORE upload, so photos/videos open fast and light on
/// the other side — profile pic, inbox photos, drawings, stories,
/// forwards, retries, all of it.
///
/// WHY WEBP AND NOT AVIF: the user asked for "AVIF or WebP", but
/// AVIF must NOT be used — Flutter has no AVIF decoder, so an
/// AVIF file cannot be displayed inside Buraq at all (Image.file /
/// Image.memory would show nothing), and the Android gallery
/// handling is patchy too. WebP is decoded natively by Flutter,
/// supported by Android/iOS galleries, and runs ~25-35% smaller
/// than JPEG at the same quality. So: WebP for every image.
///
/// * Images: decoded (EXIF orientation baked into the pixels —
///   see below), longest side capped at 1920 px, re-encoded as
///   lossy WebP quality 80. A typical 3-5 MB phone photo lands
///   at 200-500 KB. Never returns a file BIGGER than the
///   original — when the converted bytes are not smaller, null
///   is returned and the caller keeps the original.
/// * Videos: transcoded with the vendored video_compress
///   (transcoder 0.10.5) to MP4, H.264 video + AAC audio
///   (the transcoder's defaults for an .mp4 output), capped at
///   1080p — `Res1920x1080Quality` (atMost 1080x1920) keeps a
///   video that is already <=1080p at its original resolution
///   and only downscales 4K. The old MediumQuality preset was
///   actually 640p (see the Kotlin `when (quality)` in the
///   vendored plugin), which threw away too much detail; 1080p
///   is the right cap for a phone video. Same never-bigger
///   guard as images.
/// * GIFs are NEVER converted: re-encoding keeps only the first
///   frame and kills the animation — a keyboard GIF must stay a
///   GIF to animate in the bubble.
/// * Voice (audio) and documents are NOT media for this file —
///   they pass through untouched.
/// * Avatars are WebP since v1.6.5 (server 0.6.15 accepts
///   image/webp for avatars — content-type whitelist plus
///   RIFF/WEBP magic-byte check). The upload caller falls back
///   to JPEG automatically when an old server (0.6.14) 400s the
///   WebP, so the app works against both server versions — see
///   [convertAvatarForUpload] and settings _changeAvatar.
///
/// NOTHING here ever throws: every failure logs the reason and
/// returns null, and every caller falls back to uploading the
/// original file — a failed conversion must never block a send.
class MediaConvert {
  /// Longest side of an uploaded image, in px.
  static const int imageMaxDimension = 1920;

  /// Lossy WebP quality for uploaded images.
  static const int imageQuality = 80;

  /// Longest side of an uploaded avatar, in px.
  static const int avatarMaxDimension = 512;

  /// Server avatar size limit (handlers.rs AVATAR_MAX_BYTES).
  static const int avatarMaxBytes = 512 * 1024;

  /// Convert one media file for upload, by its server media kind.
  /// 'image' / 'drawing' -> WebP, 'video' -> MP4, anything else
  /// (voice, document, sticker, ...) -> null (pass through).
  static Future<File?> convertMediaFile(File file, String mediaKind) {
    switch (mediaKind) {
      case 'image':
      case 'drawing':
        return convertImageForUpload(file);
      case 'video':
        return convertVideoForUpload(file);
      default:
        return Future.value(null);
    }
  }

  /// Story media, smaller than a chat upload (v2.0.6): a story
  /// photo at 1280 px / quality 70 is ~half the bytes of the
  /// 1920 px / 80 chat version, and a story video is capped at
  /// 720p — on the user's slow mobile data that is the difference
  /// between a story that opens and one that times out.
  static Future<File?> convertStoryMediaFile(File file, String mediaKind) {
    switch (mediaKind) {
      case 'image':
        return convertImageForUpload(file, maxDimension: 1280, quality: 70);
      case 'video':
        return convertVideoForUpload(file, storySize: true);
      default:
        return Future.value(null);
    }
  }

  /// Image -> WebP (quality 80, longest side <= 1920 px).
  /// Returns the new file, or null when conversion is impossible
  /// or would not make the file smaller (caller keeps original).
  static Future<File?> convertImageForUpload(
    File file, {
    int maxDimension = imageMaxDimension,
    int quality = imageQuality,
  }) async {
    try {
      if (file.path.toLowerCase().endsWith('.gif')) return null;
      final bytes = await file.readAsBytes();
      final decoded = img.decodeImage(bytes);
      if (decoded == null) return null;
      // EXIF orientation: re-encoding strips the EXIF tag, so the
      // rotation has to be baked into the pixels FIRST — otherwise
      // a portrait phone photo comes out sideways. copyResize
      // only bakes when it resizes; a small photo skips resize
      // entirely, so this must be explicit.
      var image = img.bakeOrientation(decoded);
      if (image.width > maxDimension || image.height > maxDimension) {
        image = image.width >= image.height
            ? img.copyResize(image, width: maxDimension)
            : img.copyResize(image, height: maxDimension);
      }
      final encoded = img.encodeWebP(image, lossless: false, quality: quality);
      if (encoded.length >= bytes.length) return null;
      final out = await _convertedFile('.webp');
      await out.writeAsBytes(encoded);
      return out;
    } catch (e) {
      debugPrint('Buraq: image convert failed (${file.path}): $e');
      return null;
    }
  }

  /// Video -> MP4 (H.264 video + AAC audio), capped at 1080p.
  /// Returns the new file, or null when conversion is impossible
  /// or would not make the file smaller (caller keeps original).
  /// Stories pass [storySize] = true for the 720p cap (v2.0.6):
  /// a 1080p story video is megabytes and never finishes
  /// downloading on slow mobile data.
  static Future<File?> convertVideoForUpload(
    File file, {
    bool storySize = false,
  }) async {
    try {
      final originalSize = await file.length();
      final info = await VideoCompress.compressVideo(
        file.path,
        quality: storySize
            ? VideoQuality.Res1280x720Quality
            : VideoQuality.Res1920x1080Quality,
        deleteOrigin: false,
        frameRate: 30,
      );
      final path = info?.path;
      if (path == null || path.isEmpty) return null;
      final converted = File(path);
      if (!await converted.exists()) return null;
      if (await converted.length() >= originalSize) {
        try {
          await converted.delete();
        } catch (_) {}
        return null;
      }
      return converted;
    } catch (e) {
      debugPrint('Buraq: video convert failed (${file.path}): $e');
      return null;
    }
  }

  /// Avatar -> WebP by default (max 512 px, quality 85, stepped
  /// down to 55 if it still does not fit the server's 512 KB
  /// limit). Returns (bytes, contentType), or null when the photo
  /// cannot be read or cannot be made to fit — the caller then
  /// shows its "too large" message instead of uploading.
  /// `webp: false` produces the JPEG variant instead — the
  /// fallback for an old server (0.6.14) that 400s WebP; the
  /// caller (settings _changeAvatar) retries with it, so the
  /// upload works against both 0.6.14 and 0.6.15.
  static Future<({List<int> bytes, String contentType})?>
  convertAvatarForUpload(Uint8List bytes, {bool webp = true}) async {
    try {
      final decoded = img.decodeImage(bytes);
      if (decoded == null) return null;
      var image = img.bakeOrientation(decoded);
      if (image.width > avatarMaxDimension ||
          image.height > avatarMaxDimension) {
        image = image.width >= image.height
            ? img.copyResize(image, width: avatarMaxDimension)
            : img.copyResize(image, height: avatarMaxDimension);
      }
      var quality = 85;
      List<int> encode(int q) => webp
          ? img.encodeWebP(image, lossless: false, quality: q)
          : img.encodeJpg(image, quality: q);
      var encoded = encode(quality);
      while (encoded.length > avatarMaxBytes && quality > 55) {
        quality -= 15;
        encoded = encode(quality);
      }
      if (encoded.length > avatarMaxBytes) return null;
      return (bytes: encoded, contentType: webp ? 'image/webp' : 'image/jpeg');
    } catch (e) {
      debugPrint('Buraq: avatar convert failed: $e');
      return null;
    }
  }

  static Future<File> _convertedFile(String ext) async {
    final dir = await getApplicationDocumentsDirectory();
    final out = File(
      '${dir.path}/media/converted_${DateTime.now().millisecondsSinceEpoch}$ext',
    );
    await out.create(recursive: true);
    return out;
  }
}
