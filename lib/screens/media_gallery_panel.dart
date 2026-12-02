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
/// paged 60 at a time, thumbnails only; tapping an item SELECTS
/// it (never sends at once), and the bottom bar sends the whole
/// selection. No system picker is opened.
///
/// v1.4.2: newest first, always — the Recents album plus an
/// explicit sort by creation date, so the latest photos/videos
/// come first and older ones follow.
/// v1.4.25: the v1.4.2 Dart sort did NOT actually do that. The
/// panel asked for the album with NO filter option, so the
/// native MediaStore query had no ORDER BY at all (just
/// `LIMIT 60 OFFSET 0`) and page 0 came back in whatever order
/// the store returned — oldest first on the user's phone. The
/// Dart sort only reordered those same 60 oldest rows, so the
/// newest photo sat on a later page and never showed first.
/// Fixed at the source: the album is now requested with an
/// explicit newest-first order (DATE_ADDED desc, then
/// DATE_MODIFIED desc), so page 0 IS the newest 60. The Dart
/// sort stays as a safety net, keyed on the later of the
/// creation / modified date (a just-saved or shared image can
/// have an old creation date but a new modified date).
/// v1.4.4: MULTI-SELECT for photos too (videos already had it):
/// tap a photo and it is selected (numbered badge, in grid
/// order); tap again to deselect. The bottom bar shows Preview
/// (a swipeable full preview of everything selected) and
/// Send (n). The chat sends the selection in grid order — one
/// photo goes through the caption + mark editor as before,
/// several send directly.
class MediaGalleryPanel extends StatefulWidget {
  const MediaGalleryPanel({
    super.key,
    required this.type,
    required this.onPickMultiple,
  });

  /// RequestType.image or RequestType.video.
  final RequestType type;

  /// The selection, in grid order (newest first). The chat sends
  /// them one by one.
  final ValueChanged<List<AssetEntity>> onPickMultiple;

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

  /// The selection (v1.4.4): same instances as in [_assets], so
  /// identity comparison is stable across rebuilds.
  final Set<AssetEntity> _selected = {};

  static const _pageSize = 60;

  bool get _isVideo => widget.type == RequestType.video;

  /// The moment an asset counts as "latest" in the gallery:
  /// the later of its creation and modified dates.
  static DateTime _latestOf(AssetEntity e) {
    final created = e.createDateTime;
    final modified = e.modifiedDateTime;
    return modified.isAfter(created) ? modified : created;
  }

  /// The selection in grid order (newest first), not tap order.
  List<AssetEntity> get _selectedInOrder =>
      _assets.where((e) => _selected.contains(e)).toList();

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
    // Newest first AT THE QUERY, not after paging: without an
    // explicit order the native query has no ORDER BY, so page 0
    // comes back oldest-first and no amount of Dart-side sorting
    // of that page can bring the newest photo to the front.
    // createDate = DATE_ADDED on Android (when the file entered
    // the gallery), updateDate = DATE_MODIFIED as tiebreak.
    final albums = await PhotoManager.getAssetPathList(
      type: widget.type,
      onlyAll: true,
      filterOption: FilterOptionGroup(
        orders: const [
          OrderOption(type: OrderOptionType.createDate, asc: false),
          OrderOption(type: OrderOptionType.updateDate, asc: false),
        ],
      ),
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
      // Safety net only (the native query already returns
      // newest first): keep the whole list newest-first, keyed
      // on the later of creation / modified date — a photo
      // saved or shared just now can carry an old creation
      // date but a new modified date, and it still counts as
      // the latest photo in the gallery.
      _assets.sort((a, b) => _latestOf(b).compareTo(_latestOf(a)));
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
    setState(() {
      if (_selected.contains(entity)) {
        _selected.remove(entity);
      } else {
        _selected.add(entity);
      }
    });
  }

  /// Preview the whole selection (photos swipeable, videos
  /// playable), then Send sends all of them, in grid order.
  Future<void> _previewSelected() async {
    final selected = _selectedInOrder;
    if (selected.isEmpty) return;
    final files = <File>[];
    for (final e in selected) {
      final f = await e.loadFile();
      if (f != null) files.add(f);
    }
    if (files.isEmpty || !mounted) return;
    final send = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => _MultiPreviewPage(files: files, isVideo: _isVideo),
      ),
    );
    if (send == true && mounted) widget.onPickMultiple(selected);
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
    final ordered = _selectedInOrder;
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
              final selected = _selected.contains(entity);
              // The number in the badge = its position in the
              // selection (1 = first to send), in grid order.
              final order = selected ? ordered.indexOf(entity) + 1 : 0;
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
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.primary,
                            shape: BoxShape.circle,
                          ),
                          child: Text(
                            '$order',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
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
        // Action bar: Preview | Send (n), only once something is
        // selected — photos and videos alike.
        if (_selected.isNotEmpty)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _previewSelected,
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
                      onPressed: () => widget.onPickMultiple(_selectedInOrder),
                      icon: const Icon(Icons.send_rounded),
                      label: Text('Send (${_selected.length})'),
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

/// Full-screen preview of the whole selection (v1.4.4): swipe
/// between the selected photos/videos — photos full-screen,
/// videos playable with play/pause + seek. The bottom Send
/// button pops true and the chat sends all of them, in order.
class _MultiPreviewPage extends StatefulWidget {
  const _MultiPreviewPage({required this.files, required this.isVideo});
  final List<File> files;
  final bool isVideo;

  @override
  State<_MultiPreviewPage> createState() => _MultiPreviewPageState();
}

class _MultiPreviewPageState extends State<_MultiPreviewPage> {
  final _page = PageController();
  int _index = 1;

  @override
  void dispose() {
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.files.length;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(n > 1 ? 'Preview ($_index/${n})' : 'Preview'),
      ),
      body: Column(
        children: [
          Expanded(
            child: PageView.builder(
              controller: _page,
              itemCount: n,
              onPageChanged: (i) => setState(() => _index = i + 1),
              itemBuilder: (context, i) {
                final file = widget.files[i];
                if (!widget.isVideo) {
                  return InteractiveViewer(
                    child: Image.file(file, fit: BoxFit.contain),
                  );
                }
                return _PreviewVideoFile(file: file);
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => Navigator.pop(context, true),
                  icon: const Icon(Icons.send_rounded),
                  label: Text(n > 1 ? 'Send ($n)' : 'Send'),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One playable video page inside the multi-preview: its own
/// controller, created here and disposed with the page, so
/// swiping between videos never leaves a player running.
class _PreviewVideoFile extends StatefulWidget {
  const _PreviewVideoFile({required this.file});
  final File file;

  @override
  State<_PreviewVideoFile> createState() => _PreviewVideoFileState();
}

class _PreviewVideoFileState extends State<_PreviewVideoFile> {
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
    if (!_ready) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    }
    return Column(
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
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
              Expanded(
                child: Slider(
                  value: c.value.position.inMilliseconds.toDouble().clamp(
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
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
