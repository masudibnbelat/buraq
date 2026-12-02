// Location: lib/screens/media_gallery_panel.dart
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';

/// Device gallery grid (v1.1.35): the Photo and Video panels in
/// the chat. Shown inside a bottom sheet exactly 1/3 of the
/// screen high (the caller sets that height) — never full-screen.
/// Loads the phone's images (or videos) with photo_manager,
/// paged 60 at a time, thumbnails only; tapping an item calls
/// [onPick] with the full AssetEntity, which the chat then copies
/// into app files and sends. No system picker is opened.
class MediaGalleryPanel extends StatefulWidget {
  const MediaGalleryPanel({
    super.key,
    required this.type,
    required this.onPick,
  });

  /// RequestType.image or RequestType.video.
  final RequestType type;

  final ValueChanged<AssetEntity> onPick;

  @override
  State<MediaGalleryPanel> createState() => _MediaGalleryPanelState();
}

class _MediaGalleryPanelState extends State<MediaGalleryPanel> {
  final List<AssetEntity> _assets = [];
  final ScrollController _scroll = ScrollController();
  AssetPathEntity? _album;
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _noAccess = false;
  int _page = 0;

  static const _pageSize = 60;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _loadFirst();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore) return;
    if (_scroll.position.pixels >=
        _scroll.position.maxScrollExtent - 300) {
      _loadPage();
    }
  }

  Future<void> _loadFirst() async {
    final state = await PhotoManager.requestPermissionExtend();
    if (!mounted) return;
    if (!state.hasAccess) {
      setState(() {
        _loading = false;
        _noAccess = true;
      });
      return;
    }
    final albums = await PhotoManager.getAssetPathList(type: widget.type);
    if (!mounted) return;
    if (albums.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    _album = albums.first;
    await _loadPage();
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _loadPage() async {
    final album = _album;
    if (album == null) return;
    setState(() => _loadingMore = true);
    final page = await album.getAssetListPaged(page: _page, size: _pageSize);
    if (!mounted) return;
    setState(() {
      _assets.addAll(page);
      _page++;
      _hasMore = page.length == _pageSize;
      _loadingMore = false;
    });
  }

  String _formatDuration(int seconds) {
    final m = seconds ~/ 60;
    final s = seconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = widget.type == RequestType.video;
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_noAccess) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            isVideo
                ? 'Allow Photos access in Settings to pick a video.'
                : 'Allow Photos access in Settings to pick a photo.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    if (_assets.isEmpty) {
      return Center(
        child: Text(isVideo ? 'No videos on this phone.' : 'No photos on this phone.'),
      );
    }
    return GridView.builder(
      controller: _scroll,
      padding: const EdgeInsets.all(4),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 4,
        mainAxisSpacing: 4,
      ),
      itemCount: _assets.length,
      itemBuilder: (context, i) {
        final entity = _assets[i];
        return GestureDetector(
          onTap: () => widget.onPick(entity),
          child: Stack(
            fit: StackFit.expand,
            children: [
              FutureBuilder<Uint8List?>(
                future: entity.thumbnailDataWithSize(
                  const ThumbnailSize.square(200),
                ),
                builder: (context, snap) {
                  final bytes = snap.data;
                  if (bytes == null) {
                    return Container(color: Colors.black12);
                  }
                  return Image.memory(bytes, fit: BoxFit.cover);
                },
              ),
              if (isVideo)
                Positioned(
                  right: 4,
                  bottom: 4,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _formatDuration(entity.duration),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
