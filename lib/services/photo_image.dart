// Location: lib/services/photo_image.dart
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;

import 'e2ee_service.dart';
import 'photo_key_service.dart';

/// A network image that understands encrypted photos (v2.3.0).
///
/// Drop-in replacement for [NetworkImage] wherever a profile
/// avatar or group photo URL is shown: it fetches the bytes, and
/// when they start with the "TPE1" magic it decrypts them with
/// the photo key (profile key for `/users/<name>/avatar`, group
/// photo key for `/groups/<id>/photo`) before decoding.
/// Plaintext photos (old uploads, old app versions) load exactly
/// as before — the magic check decides, not the content type.
///
/// When the key is missing the load throws (the widget shows its
/// fallback, as it does for any failed image) AND a key request
/// goes out for profile photos (the URL names the owner). Group
/// photos cannot be requested from here — the provider never sees
/// the member list — so the screens that render a group call
/// `PhotoKeyService.ensureGroupPhotoKey` when the group loads.
/// When the key arrives, [PhotoKeyService.keysVersion] bumps and
/// the avatar widgets rebuild, so the photo appears then.
class PhotoNetworkImage extends ImageProvider<PhotoNetworkImage> {
  const PhotoNetworkImage(this.url);

  final String url;

  @override
  Future<PhotoNetworkImage> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<PhotoNetworkImage>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    PhotoNetworkImage key,
    ImageDecoderCallback decode,
  ) {
    final chunkEvents = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode, chunkEvents),
      chunkEvents: chunkEvents.stream,
      scale: 1.0,
      debugLabel: key.url,
    );
  }

  Future<ui.Codec> _loadAsync(
    PhotoNetworkImage key,
    ImageDecoderCallback decode,
    StreamController<ImageChunkEvent> chunkEvents,
  ) async {
    final res = await http
        .get(Uri.parse(key.url))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StateError('photo ${res.statusCode}');
    }
    List<int> bytes = res.bodyBytes;
    if (E2eeService.isEncryptedPhoto(bytes)) {
      final photoKey = await keyForUrl(key.url);
      if (photoKey == null) {
        _requestKeyForUrl(key.url);
        throw StateError('photo key missing');
      }
      bytes = await E2eeService.decryptPhotoBytes(bytes, photoKey);
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      Uint8List.fromList(bytes),
    );
    return decode(buffer);
  }

  /// The photo key for a photo URL, or null when not held yet.
  /// Public so the full-screen viewer can decrypt before saving
  /// (it must never save ciphertext to the gallery).
  static Future<String?> keyForUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final segments = uri.pathSegments;
    // /users/<username>/avatar
    if (segments.length >= 3 &&
        segments[0] == 'users' &&
        segments[2] == 'avatar') {
      return E2eeService.instance.profileKeyFor(
        Uri.decodeComponent(segments[1]),
      );
    }
    // /groups/<id>/photo
    if (segments.length >= 3 &&
        segments[0] == 'groups' &&
        segments[2] == 'photo') {
      return E2eeService.instance.groupPhotoKeyFor(segments[1]);
    }
    return null;
  }

  void _requestKeyForUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final segments = uri.pathSegments;
    if (segments.length >= 3 &&
        segments[0] == 'users' &&
        segments[2] == 'avatar') {
      PhotoKeyService.instance.requestProfileKey(
        Uri.decodeComponent(segments[1]),
      );
    }
    // Group photos: no member list here — the screens request.
  }

  @override
  bool operator ==(Object other) =>
      other is PhotoNetworkImage && other.url == url;

  @override
  int get hashCode => url.hashCode;
}
