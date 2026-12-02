// Location: lib/screens/media_gallery_panel.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';

/// Device gallery grid (v1.1.35): the Photo and Video panels in
/// the chat. Shown inside a bottom sheet exactly 1/3 of the
/// screen high (the caller sets that height) — never full-screen.
/// Loads the phone's images (or videos) with photo_manager,
/// paged 60 at a time, thumbnails only; tapping an item calls
/// [onPick] with the full AssetEntity, which the chat then copies
/// into app files and sends. No system picker is opened.
///
/// v1.4.2: newest first, always — the Recents album plus an
/// explicit sort by creation date, so the latest photos/videos
/// come first and older ones follow. Videos no longer send on
/// tap: tapping SELECTS (checkmark), then Preview plays it
/// full-screen or Send sends it.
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

  /// Selected video (v1.4.2): tap selects, Send sends, Preview plays.
  AssetEntity? _selectedVideo;

  static const _pageSize = 60;

  bool get _isVideo => widget.type == RequestType.video;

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
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 300) {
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
    // Recents only: the latest photos/videos, not one album.
    final albums = await PhotoManager.getAssetPathList(
      type: widget.type,
      onlyAll: true,
    );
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
      // Newest first, always: the album order is not guaranteed,
      // so sort by creation date explicitly on every page.
      _assets.sort((a, b) => b.createDateTime.compareTo(a.createDateTime));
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

  void _onTap(AssetEntity entity) {
    if (!_isVideo) {
      widget.onPick(entity);
      return;
    }
    setState(() {
      _selectedVideo = _selectedVideo == entity ? null : entity;
    });
  }

  Future<void> _previewVideo(AssetEntity entity) async {
    final file = await entity.loadFile();
    if (file == null || !mounted) return;
    final send = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => _VideoPreviewPage(file: file)),
    );
    if (send == true && mounted) widget.onPick(entity);
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = _isVideo;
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
        child: Text(
          isVideo ? 'No videos on this phone.' : 'No photos on this phone.',
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: GridView.builder(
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
              final selected = _selectedVideo == entity;
              return GestureDetector(
                onTap: () => _onTap(entity),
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
                    if (selected) ...[
                      Container(
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: Theme.of(context).colorScheme.primary,
                            width: 3,
                          ),
                          color: Theme.of(
                            context,
                          ).colorScheme.primary.withValues(alpha: 0.15),
                        ),
                      ),
                      Positioned(
                        top: 6,
                        right: 6,
                        child: Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.primary,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.check_rounded,
                            color: Colors.white,
                            size: 16,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
        // Video action bar: Preview | Send, only once a video is
        // selected. Photos still send on tap, unchanged.
        if (isVideo && _selectedVideo != null)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _previewVideo(_selectedVideo!),
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: const Text('Preview'),
                      style: OutlinedButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () => widget.onPick(_selectedVideo!),
                      icon: const Icon(Icons.send_rounded),
                      label: const Text('Send'),
                      style: FilledButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Full-screen video preview before sending (v1.4.2): tap to
/// play / pause, seek bar + duration, and a Send button at the
/// bottom. Pops true when the user taps Send.
class _VideoPreviewPage extends StatefulWidget {
  const _VideoPreviewPage({required this.file});
  final File file;

  @override
  State<_VideoPreviewPage> createState() => _VideoPreviewPageState();
}

class _VideoPreviewPageState extends State<_VideoPreviewPage> {
  late final VideoPlayerController _controller;
  bool _ready = false;
  int _lastSecond = -1;
  bool _lastPlaying = false;

  @override
  void initState() {
    super.initState();
    final c = VideoPlayerController.file(widget.file);
    _controller = c;
    // Rebuild only when the second or the playing state changes,
    // so the progress bar stays live without a rebuild per frame.
    c.addListener(() {
      if (!mounted) return;
      final sec = c.value.position.inSeconds;
      final playing = c.value.isPlaying;
      if (sec != _lastSecond || playing != _lastPlaying) {
        _lastSecond = sec;
        _lastPlaying = playing;
        setState(() {});
      }
    });
    c.initialize().then((_) {
      if (!mounted) return;
      setState(() => _ready = true);
      c.play();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  void _toggle() {
    final c = _controller;
    if (!c.value.isInitialized) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
      } else {
        c.play();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Preview'),
      ),
      body: !_ready
          ? const Center(child: CircularProgressIndicator(color: Colors.white))
          : Column(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: _toggle,
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: c.value.aspectRatio,
                        child: VideoPlayer(c),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 16, 8),
                  child: Row(
                    children: [
                      IconButton(
                        icon: Icon(
                          c.value.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 32,
                        ),
                        onPressed: _toggle,
                      ),
                      Text(
                        _fmt(c.value.position),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          value: c.value.position.inMilliseconds
                              .toDouble()
                              .clamp(
                                0,
                                c.value.duration.inMilliseconds.toDouble(),
                              ),
                          max: c.value.duration.inMilliseconds.toDouble() > 0
                              ? c.value.duration.inMilliseconds.toDouble()
                              : 1,
                          activeColor: Colors.white,
                          inactiveColor: Colors.white38,
                          onChanged: (v) {
                            c.seekTo(Duration(milliseconds: v.toInt()));
                            setState(() {});
                          },
                        ),
                      ),
                      Text(
                        _fmt(c.value.duration),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: () => Navigator.pop(context, true),
                        icon: const Icon(Icons.send_rounded),
                        label: const Text('Send video'),
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
