// Location: lib/services/media_compress.dart
import 'dart:io';

import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:video_compress/video_compress.dart';

/// Media compression before sending (v1.4.2): smaller files mean
/// less storage and faster uploads, on both phones.
/// * Photo / drawing: decoded, resized to max 1280 px on the long
///   side, re-encoded as lossy WebP (quality 75). A typical 3-5 MB
///   phone photo lands at 150-400 KB. The file extension becomes
///   .webp — the receiver renders it as a normal image.
/// * Video: re-encoded at Medium quality (720p-ish, 30 fps) through
///   the platform ffmpeg. A long 1080p clip shrinks several times.
/// Both helpers return the NEW file, or null when compression is
/// not possible / not smaller — the caller then keeps the original
/// file untouched. Nothing here ever deletes the original.
class MediaCompress {
  static Future<File?> compressImage(File file) async {
    try {
      final bytes = await file.readAsBytes();
      final decoded = img.decodeImage(bytes);
      if (decoded == null) return null;
      var image = decoded;
      const maxSide = 1280;
      if (image.width > maxSide || image.height > maxSide) {
        image = image.width >= image.height
            ? img.copyResize(image, width: maxSide)
            : img.copyResize(image, height: maxSide);
      }
      final encoded = img.encodeWebP(image, lossless: false, quality: 75);
      if (encoded.length >= bytes.length) return null;
      final dir = await getApplicationDocumentsDirectory();
      final out = File(
        '${dir.path}/media/compressed_${DateTime.now().millisecondsSinceEpoch}.webp',
      );
      await out.create(recursive: true);
      await out.writeAsBytes(encoded);
      return out;
    } catch (_) {
      return null;
    }
  }

  static Future<File?> compressVideo(File file) async {
    try {
      final originalSize = await file.length();
      final info = await VideoCompress.compressVideo(
        file.path,
        quality: VideoQuality.MediumQuality,
        deleteOrigin: false,
        frameRate: 30,
      );
      final path = info?.path;
      if (path == null || path.isEmpty) return null;
      final compressed = File(path);
      if (!await compressed.exists()) return null;
      if (await compressed.length() >= originalSize) {
        // Already small — keep the original, don't waste the copy.
        try {
          await compressed.delete();
        } catch (_) {}
        return null;
      }
      return compressed;
    } catch (_) {
      return null;
    }
  }
}
