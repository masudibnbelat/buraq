// Location: lib/screens/media_gallery_panel.dart
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';

import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'photo_editor_screen.dart';

/// What the full-screen preview returns when the user taps its
/// small round Send button: the files to send (edited copies
/// where the user cropped / marked a photo, originals
/// otherwise), the caption per file index, and whether anything
/// was edited in the preview — edited files are sent directly
/// by the chat, unedited selections go through the old
/// onPickMultiple path (one photo still gets the editor there).
typedef PreviewSendResult = ({
  List<File> files,
  Map<int, String> captions,
  bool edited,
});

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
/// v1.6.6: SINGLE-PICK mode for the profile photo (see
/// settings _changeAvatar) — [singleSelect] + [onPickSingle]:
/// tapping one photo picks it at once, no badges, no Preview /
/// Send bar. And an ALBUM SWITCHER: the panel now loads all
/// albums (Recents first, the default) with a dropdown to switch
/// — the same newest-first order per album. The chat keeps its
/// old multi-select behaviour unchanged.
/// v1.6.7: Add Story uses this same single-pick mode
/// (stories_screen _addMediaStory) — this panel is THE one
/// gallery picker in the app (chat multi-select, profile photo,
/// story), so one edit here fixes all three places.
class MediaGalleryPanel extends StatefulWidget {
  const MediaGalleryPanel({
    super.key,
    required this.type,
    this.onPickMultiple,
    this.onPickEdited,
    this.singleSelect = false,
    this.onPickSingle,
  });

  /// RequestType.image or RequestType.video.
  final RequestType type;

  /// The selection, in grid order (newest first). The chat sends
  /// them one by one. Multi-select mode only — unused when
  /// [singleSelect] is true.
  final ValueChanged<List<AssetEntity>>? onPickMultiple;

  /// Single-pick mode (v1.6.6, profile photo): tapping a photo
  /// picks it at once — no multi-select badges, no Preview /
  /// Send bar. Gets the tapped asset; the caller pops the sheet.
  final bool singleSelect;
  final ValueChanged<AssetEntity>? onPickSingle;

  /// Edited files from the full-screen preview (v1.4.44): the
  /// files to send directly, in order, with the caption per
  /// file index. Called instead of [onPickMultiple] when the
  /// user cropped / marked a photo in the preview — the edited
  /// file must NOT go through the editor a second time.
  final void Function(List<File> files, Map<int, String> captions)?
  onPickEdited;

  @override
  State<MediaGalleryPanel> createState() => _MediaGalleryPanelState();
}

class _MediaGalleryPanelState extends State<MediaGalleryPanel> {
  final List<AssetEntity> _assets = [];
  final ScrollController _scroll = ScrollController();
  final List<AssetPathEntity> _albums = [];
  AssetPathEntity? _album;
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _noAccess = false;
  int _page = 0;

  /// Gallery-change refresh (v2.5.10): a photo taken / saved while
  /// the panel is open shows up by itself (debounced).
  Timer? _changeDebounce;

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
    PhotoManager.addChangeCallback(_onGalleryChanged);
    PhotoManager.startChangeNotify();
  }

  @override
  void dispose() {
    _changeDebounce?.cancel();
    PhotoManager.removeChangeCallback(_onGalleryChanged);
    PhotoManager.stopChangeNotify();
    _scroll.dispose();
    super.dispose();
  }

  void _onGalleryChanged(MethodCall call) {
    _changeDebounce?.cancel();
    _changeDebounce = Timer(const Duration(milliseconds: 700), () {
      if (!mounted || _loading || _loadingMore) return;
      // Keep the user's selection untouched while they pick —
      // the refresh only runs when nothing is selected.
      if (_selected.isNotEmpty) return;
      _albums.clear();
      _assets.clear();
      _page = 0;
      _hasMore = true;
      _loadFirst();
    });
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
    // All albums (v1.6.6 — was Recents only): Recents first, the
    // default, plus Camera, Downloads, WhatsApp, etc. behind the
    // dropdown. Newest first AT THE QUERY, not after paging: without
    // an explicit order the native query has no ORDER BY, so page 0
    // comes back oldest-first and no amount of Dart-side sorting
    // of that page can bring the newest photo to the front.
    // createDate = DATE_ADDED on Android (when the file entered
    // the gallery), updateDate = DATE_MODIFIED as tiebreak.
    final albums = await PhotoManager.getAssetPathList(
      type: widget.type,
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
    _albums.addAll(albums);
    // Recents (the "all" album) first, always — the native order
    // is not guaranteed, and the default view must stay Recents.
    final allIndex = _albums.indexWhere((a) => a.isAll);
    if (allIndex > 0) {
      final all = _albums.removeAt(allIndex);
      _albums.insert(0, all);
    }
    _album = _albums.first;
    await _loadPage();
    if (mounted) setState(() => _loading = false);
  }

  /// Switch album (v1.6.6): reload from page 0 with the same
  /// newest-first order, selection cleared — a photo picked in
  /// one album must not stay selected in another.
  Future<void> _switchAlbum(AssetPathEntity album) async {
    if (album == _album) return;
    setState(() {
      _album = album;
      _assets.clear();
      _selected.clear();
      _page = 0;
      _hasMore = true;
      _loadingMore = false;
    });
    await _loadPage();
  }

  Future<void> _loadPage() async {
    final album = _album;
    if (album == null) return;
    setState(() => _loadingMore = true);
    final page = await album.getAssetListPaged(page: _page, size: _pageSize);
    if (!mounted) return;
    setState(() {
      // Safety net only (the native query already returns
      // newest first): sort THIS PAGE newest-first, keyed on the
      // later of creation / modified date — a photo saved or
      // shared just now can carry an old creation date but a new
      // modified date. v2.5.10: only the new page is sorted, not
      // the whole list on every load (that was O(n log n) per
      // page AND made already-visible tiles jump around while
      // scrolling).
      final sorted = [...page]
        ..sort((a, b) => _latestOf(b).compareTo(_latestOf(a)));
      _assets.addAll(sorted);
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
    // Single-pick mode (v1.6.6): tapping picks at once — no
    // selection state, no badges, no action bar.
    if (widget.singleSelect) {
      widget.onPickSingle?.call(entity);
      return;
    }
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
  /// One photo opens the photo editor itself as the full-screen
  /// preview (v1.4.44) — it already has the crop tools, the
  /// colour marker, the caption field and the small round
  /// send icon, so the user edits right in the preview and the
  /// edited photo is sent directly, never through the editor
  /// a second time. Several photos / videos open the swipeable
  /// preview page below, which has the same tools per photo.
  Future<void> _previewSelected() async {
    final selected = _selectedInOrder;
    if (selected.isEmpty) return;
    final files = <File>[];
    for (final e in selected) {
      final f = await e.loadFile();
      if (f != null) files.add(f);
    }
    if (files.isEmpty || !mounted) return;
    if (!_isVideo && files.length == 1) {
      final edited = await Navigator.push<PhotoEditResult?>(
        context,
        MaterialPageRoute(
          builder: (_) => PhotoEditorScreen(imagePath: files.first.path),
        ),
      );
      if (edited == null || !mounted) return;
      final onEdited = widget.onPickEdited;
      if (onEdited != null) {
        onEdited([File(edited.path)], {0: edited.caption});
      } else {
        widget.onPickMultiple?.call(selected);
      }
      return;
    }
    final result = await Navigator.push<PreviewSendResult?>(
      context,
      MaterialPageRoute(
        builder: (_) => _MultiPreviewPage(files: files, isVideo: _isVideo),
      ),
    );
    if (result == null || !mounted) return;
    // v2.5.9: a video caption counts as edited too — the preview
    // is the only place a video caption is typed, and the plain
    // onPickMultiple path drops captions, so a captioned video
    // must go through onPickEdited like a cropped photo.
    if ((result.edited || result.captions.isNotEmpty) &&
        widget.onPickEdited != null) {
      widget.onPickEdited!(result.files, result.captions);
    } else {
      widget.onPickMultiple?.call(selected);
    }
  }

  /// Long-press a photo: big zoomable look before selecting
  /// (v2.5.10). Videos keep the normal tap-to-select.
  void _quickPreview(AssetEntity entity) {
    if (_isVideo || widget.singleSelect) return;
    showDialog<void>(
      context: context,
      builder: (_) => _QuickPreviewDialog(entity: entity),
    );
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
    // Selection badge numbers, computed ONCE per build (the old
    // code did an O(n) indexOf per tile = O(n^2) per rebuild).
    final orderOf = <String, int>{};
    {
      var n = 0;
      for (final e in _assets) {
        if (_selected.contains(e)) orderOf[e.id] = ++n;
      }
    }
    return Column(
      children: [
        // Album switcher (v1.6.6): Recents by default; more than
        // one album on the phone shows the dropdown. Hidden when
        // there is only Recents — nothing to switch to.
        if (_albums.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: DropdownButton<AssetPathEntity>(
                value: _album,
                underline: const SizedBox.shrink(),
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
                items: _albums
                    .map((a) => DropdownMenuItem(value: a, child: Text(a.name)))
                    .toList(),
                onChanged: (a) {
                  if (a != null) _switchAlbum(a);
                },
              ),
            ),
          ),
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
            // Smoothness (v2.5.10): decode a bit ahead of the
            // viewport, no keep-alive per tile, one repaint layer
            // per tile — and the thumbnail future is created ONCE
            // per tile (see _GalleryTile), not on every rebuild.
            cacheExtent: 900,
            addAutomaticKeepAlives: false,
            itemBuilder: (context, i) {
              final entity = _assets[i];
              final order = orderOf[entity.id] ?? 0;
              return _GalleryTile(
                key: ValueKey(entity.id),
                entity: entity,
                isVideo: isVideo,
                order: order,
                durationLabel: isVideo ? _formatDuration(entity.duration) : '',
                onTap: () => _onTap(entity),
                onLongPress: () => _quickPreview(entity),
              );
            },
          ),
        ),
        // Action bar: Preview | Send (n), only once something is
        // selected — photos and videos alike. Never in single-pick
        // mode (v1.6.6): a tap there picks at once.
        if (_selected.isNotEmpty && !widget.singleSelect)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              // v1.7.0: shared pills — Preview neutral, Send
              // primary, equal flex, ~3.3% gap.
              child: Row(
                children: [
                  BuraqPillButton(
                    icon: Icons.play_arrow_rounded,
                    label: 'Preview',
                    onPressed: _previewSelected,
                    variant: BuraqPillVariant.neutral,
                    expanded: true,
                  ),
                  SizedBox(width: Responsive.wPct(context, 0.033)),
                  BuraqPillButton(
                    icon: Icons.send_rounded,
                    label: 'Send (${_selected.length})',
                    onPressed: () =>
                        widget.onPickMultiple?.call(_selectedInOrder),
                    variant: BuraqPillVariant.primary,
                    expanded: true,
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
/// v2.5.9: videos get a caption field here (photos get theirs
/// in the editor). Pen / crop on VIDEO is not here on purpose:
/// drawing on or cropping a video means re-encoding the whole
/// file (ffmpeg, ~30 MB added to the APK and slow on the phone)
/// — a photo is pixels that can be cut in Dart, a video is not.
/// If the user wants it anyway, that is a ffmpeg dependency,
/// not a preview tweak.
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

  /// The files being previewed (v1.4.44): a mutable copy, so an
  /// edited photo replaces its original in place. Captions come
  /// from the editor, per page index.
  late List<File> _files;
  final Map<int, String> _captions = {};
  bool _edited = false;

  /// Caption field for videos (v2.5.9): one controller, swapped
  /// per page — the text is saved into _captions on page change
  /// and on Send, so swiping back never loses a caption.
  final _captionCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _files = List.of(widget.files);
  }

  @override
  void dispose() {
    _captionCtrl.dispose();
    _page.dispose();
    super.dispose();
  }

  void _saveCaption() {
    final text = _captionCtrl.text.trim();
    if (text.isEmpty) {
      _captions.remove(_index - 1);
    } else {
      _captions[_index - 1] = text;
    }
  }

  /// Crop + colour marker for the current photo (v1.4.44): opens
  /// the existing photo editor — same crop tools (Free / 1:1 /
  /// 4:3 / 16:9, drag corners) and colour marker (pen, colours,
  /// undo / redo / clear) as the single-photo flow, no second
  /// implementation. The edited file replaces this page's file
  /// and the caption is kept; Send then sends the edited photo
  /// directly. Videos have no edit button.
  Future<void> _editCurrent() async {
    if (widget.isVideo) return;
    final i = _index - 1;
    final edited = await Navigator.push<PhotoEditResult?>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            PhotoEditorScreen(imagePath: _files[i].path, title: 'Edit photo'),
      ),
    );
    if (edited == null || !mounted) return;
    setState(() {
      _files[i] = File(edited.path);
      _captions[i] = edited.caption;
      _edited = true;
    });
  }

  void _send() {
    // Videos: save the caption typed on this page first.
    if (widget.isVideo) _saveCaption();
    Navigator.pop(context, (
      files: _files,
      captions: _captions,
      edited: _edited,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final n = _files.length;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(n > 1 ? 'Preview ($_index/${n})' : 'Preview'),
        actions: [
          // Photos only: crop + colour marker for this photo.
          if (!widget.isVideo)
            IconButton(
              icon: const Icon(Icons.edit_rounded),
              tooltip: 'Crop & mark',
              onPressed: _editCurrent,
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: PageView.builder(
              controller: _page,
              itemCount: n,
              onPageChanged: (i) {
                // Videos: keep the caption typed on the page
                // being left, load the next page's caption.
                if (widget.isVideo) {
                  _saveCaption();
                  _captionCtrl.text = _captions[i] ?? '';
                }
                setState(() => _index = i + 1);
              },
              itemBuilder: (context, i) {
                final file = _files[i];
                if (!widget.isVideo) {
                  return InteractiveViewer(
                    child: Image.file(file, fit: BoxFit.contain),
                  );
                }
                return _PreviewVideoFile(file: file);
              },
            ),
          ),
          // Caption for videos (v2.5.9): photos get theirs in
          // the editor; videos have no editor, so the caption
          // lives here, per page.
          if (widget.isVideo)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: TextField(
                controller: _captionCtrl,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                  hintText: 'Add a caption (optional)',
                  hintStyle: TextStyle(color: Colors.white54),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(24)),
                  ),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                ),
              ),
            ),
          // Small round icon-only Send button (v1.4.44): just the
          // send icon, no text, no full-width bar — the old
          // full-width "Send (n)" button is gone.
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Row(
                children: [
                  if (n > 1)
                    Text(
                      '$_index of $n',
                      style: const TextStyle(color: Colors.white70),
                    ),
                  const Spacer(),
                  FilledButton(
                    onPressed: _send,
                    style: FilledButton.styleFrom(
                      shape: const CircleBorder(),
                      padding: const EdgeInsets.all(12),
                      minimumSize: const Size(48, 48),
                    ),
                    child: const Icon(Icons.send_rounded, size: 22),
                  ),
                ],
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


/// Small in-memory LRU of decoded thumbnail bytes (v2.5.10), so a
/// tile scrolled away and back — or rebuilt after a selection tap —
/// never goes back to the native side for the same picture.
class _ThumbCache {
  static const _max = 400;
  static final LinkedHashMap<String, Uint8List> _map =
      LinkedHashMap<String, Uint8List>();

  static Uint8List? get(String id) {
    final v = _map.remove(id);
    if (v != null) _map[id] = v; // refresh recency
    return v;
  }

  static void put(String id, Uint8List bytes) {
    _map.remove(id);
    _map[id] = bytes;
    while (_map.length > _max) {
      _map.remove(_map.keys.first);
    }
  }
}

/// One grid tile (v2.5.10). The old grid built a NEW
/// `thumbnailDataWithSize` future inside every `itemBuilder` call,
/// so each selection tap re-requested every visible thumbnail
/// (blank flash + native round-trips = the lag). Here the bytes are
/// loaded once in initState (cache first), shown with
/// gaplessPlayback and a short fade, and the tile is isolated in
/// its own RepaintBoundary.
class _GalleryTile extends StatefulWidget {
  const _GalleryTile({
    super.key,
    required this.entity,
    required this.isVideo,
    required this.order,
    required this.durationLabel,
    required this.onTap,
    required this.onLongPress,
  });

  final AssetEntity entity;
  final bool isVideo;

  /// 0 = not selected, else the badge number.
  final int order;
  final String durationLabel;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  State<_GalleryTile> createState() => _GalleryTileState();
}

class _GalleryTileState extends State<_GalleryTile> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _bytes = _ThumbCache.get(widget.entity.id);
    if (_bytes == null) _load();
  }

  Future<void> _load() async {
    final id = widget.entity.id;
    final data = await widget.entity.thumbnailDataWithSize(
      const ThumbnailSize.square(256),
      quality: 80,
    );
    if (data == null) return;
    _ThumbCache.put(id, data);
    if (mounted) setState(() => _bytes = data);
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final selected = widget.order > 0;
    final bytes = _bytes;
    return RepaintBoundary(
      child: GestureDetector(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        child: Stack(
          fit: StackFit.expand,
          children: [
            const ColoredBox(color: Colors.black12),
            if (bytes != null)
              Image.memory(
                bytes,
                fit: BoxFit.cover,
                cacheWidth: 256,
                gaplessPlayback: true,
                frameBuilder: (context, child, frame, sync) {
                  if (sync) return child;
                  return AnimatedOpacity(
                    opacity: frame == null ? 0 : 1,
                    duration: const Duration(milliseconds: 150),
                    child: child,
                  );
                },
              ),
            if (widget.isVideo)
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
                    widget.durationLabel,
                    style: const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ),
              ),
            if (selected) ...[
              DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(color: primary, width: 3),
                  color: primary.withValues(alpha: 0.15),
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
                    color: primary,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '${widget.order}',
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
      ),
    );
  }
}

/// Long-press look at one photo (v2.5.10): full screen, pinch to
/// zoom, tap anywhere to close. Loads a ~1200px render, not the
/// full original, so it opens instantly.
class _QuickPreviewDialog extends StatelessWidget {
  const _QuickPreviewDialog({required this.entity});
  final AssetEntity entity;

  @override
  Widget build(BuildContext context) {
    return Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.pop(context),
        child: FutureBuilder<Uint8List?>(
          future: entity.thumbnailDataWithSize(
            const ThumbnailSize(1200, 1200),
            quality: 90,
          ),
          builder: (context, snap) {
            final bytes = snap.data;
            if (bytes == null) {
              return const Center(child: CircularProgressIndicator());
            }
            return InteractiveViewer(
              maxScale: 5,
              child: Center(child: Image.memory(bytes, fit: BoxFit.contain)),
            );
          },
        ),
      ),
    );
  }
}
