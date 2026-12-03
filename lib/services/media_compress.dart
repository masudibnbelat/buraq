// Location: lib/services/media_compress.dart
import 'dart:io';

import 'media_convert.dart';

/// Media compression before sending (v1.4.2, spec upgraded
/// v1.6.4): smaller files mean less storage and faster uploads,
/// on both phones. This class is kept so existing callers keep
/// working — the real work lives in [MediaConvert], the one
/// shared converter for every upload entry point.
///
/// * Photo / drawing: decoded (EXIF orientation baked in),
///   longest side capped at 1920 px, re-encoded as lossy WebP
///   quality 80. A typical 3-5 MB phone photo lands at 200-500
///   KB. GIFs are never touched (re-encoding kills the
///   animation). Never returns a file bigger than the original.
/// * Video: re-encoded to MP4 (H.264 + AAC), capped at 1080p —
///   a video already <=1080p keeps its resolution, 4K is
///   downscaled. Never returns a file bigger than the original.
/// Both helpers return the NEW file, or null when compression is
/// not possible / not smaller — the caller then keeps the
/// original file untouched. Nothing here ever deletes the
/// original, and nothing here ever throws.
class MediaCompress {
  static Future<File?> compressImage(File file) =>
      MediaConvert.convertImageForUpload(file);

  static Future<File?> compressVideo(File file) =>
      MediaConvert.convertVideoForUpload(file);
}
