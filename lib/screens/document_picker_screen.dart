// Location: lib/screens/document_picker_screen.dart
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';

import '../widgets/pill_button.dart';

/// Document Manager (v2.5.10 rewrite): lists ALL documents on the
/// phone in one list, with search, type filters and sorting.
///
/// WHY IT WAS EMPTY BEFORE: on Android 11+ the READ_MEDIA_* /
/// photo permissions only cover photos, videos and audio. A scan
/// of Download / Documents for PDF, DOCX, XLSX... silently returned
/// nothing, even with the permission "granted". The only way to
/// list other apps' documents is "All files access"
/// (MANAGE_EXTERNAL_STORAGE) — declared in the manifest and asked
/// for through MainActivity's "burak/storage" channel. The user
/// allows it once in the system screen; when they come back the
/// scan starts by itself.
///
/// v2.5.10 also moves the folder walk into a background isolate
/// (the old one ran on the UI thread, awaiting every folder one
/// by one), scans the whole shared storage instead of only
/// Download / Documents / WhatsApp, and adds type chips, sort and
/// pull-to-refresh.
///
/// Returns the picked file's absolute path via
/// `Navigator.pop(context, path)` (a String), or null when
/// cancelled / back. No sending logic lives here — the caller
/// (chat screen) copies / sends the returned path.
class DocumentPickerScreen extends StatefulWidget {
  const DocumentPickerScreen({super.key});

  @override
  State<DocumentPickerScreen> createState() => _DocumentPickerScreenState();
}

enum _DocFilter { all, pdf, word, sheet, slides, archive, other }

enum _DocSort { newest, name, size }

class _DocumentPickerScreenState extends State<DocumentPickerScreen>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('burak/storage');

  final _search = TextEditingController();
  /// Last finished scan (v2.5.10): reopening the screen shows it at
  /// once while a fresh scan runs in the background.
  static List<_DocEntry> _cache = const [];

  List<_DocEntry> _docs = const [];
  Isolate? _isolate;
  ReceivePort? _port;
  bool _scanning = false;
  bool _loading = true;
  bool _needsAllFiles = false;
  bool _waitingForSettings = false;
  String _query = '';
  _DocFilter _filter = _DocFilter.all;
  _DocSort _sort = _DocSort.newest;
  // v2.6.1: cache the filtered+sorted list so rebuilds don't re-sort
  // on every frame while the scan is streaming results.
  List<_DocEntry>? _filteredCache;
  String _lastQuery = '';
  _DocFilter _lastFilter = _DocFilter.all;
  _DocSort _lastSort = _DocSort.newest;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopScan();
    _search.dispose();
    super.dispose();
  }

  /// Back from the system "All files access" screen: check again
  /// and scan at once, so the user never has to tap anything.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _waitingForSettings) {
      _waitingForSettings = false;
      _start();
    }
  }

  Future<bool> _hasAllFiles() async {
    try {
      return await _channel.invokeMethod<bool>('hasAllFilesAccess') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _openAllFilesSettings() async {
    _waitingForSettings = true;
    try {
      // v2.6.2: if the system screen could not be opened at all,
      // clear the flag so a later resume does not trigger a
      // spurious re-scan.
      final opened =
          await _channel.invokeMethod<bool>('requestAllFilesAccess') ?? false;
      if (!opened) _waitingForSettings = false;
    } catch (_) {
      _waitingForSettings = false;
    }
  }

  Future<void> _start() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _needsAllFiles = false;
    });
    // Android 10 and below: the normal storage permission is what
    // lets the scan read; the channel answers true there, so ask
    // for it (best effort — the result does not gate the scan).
    try {
      await PhotoManager.requestPermissionExtend();
    } catch (_) {}
    final ok = await _hasAllFiles();
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _loading = false;
        _needsAllFiles = true;
      });
      return;
    }
    await _scan();
  }

  void _stopScan() {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _port?.close();
    _port = null;
  }

  /// Streaming scan (v2.5.10): the background isolate sends results
  /// in small batches, so documents appear while it is still
  /// walking. It visits Download / Documents / WhatsApp / Telegram
  /// FIRST (where recent files almost always are), then the rest of
  /// the storage. The list is always shown newest first.
  Future<void> _scan() async {
    _stopScan();
    final port = ReceivePort();
    _port = port;
    final fresh = <_DocEntry>[];
    final done = Completer<void>();
    setState(() {
      _scanning = true;
      _loading = false;
      if (_docs.isEmpty) _docs = _cache;
    });
    try {
      _isolate = await Isolate.spawn(_scanEntry, port.sendPort);
    } catch (_) {
      if (mounted) setState(() => _scanning = false);
      return;
    }
    port.listen((msg) {
      if (!mounted) return;
      if (msg is List) {
        fresh.addAll(msg.cast<_DocEntry>());
        // No old cache to keep on screen: show the fresh ones live.
        if (_cache.isEmpty) {
          setState(() {
            _docs = List.of(fresh);
            _filteredCache = null; // invalidate sort cache
          });
        }
      } else {
        _cache = List.of(fresh);
        setState(() {
          _docs = List.of(fresh);
          _filteredCache = null; // invalidate sort cache
          _scanning = false;
        });
        _stopScan();
        if (!done.isCompleted) done.complete();
      }
    });
    return done.future;
  }

  /// Isolate entry: walks the priority folders first, then the rest
  /// of shared storage. Sends `List<_DocEntry>` batches, then `null`.
  static void _scanEntry(SendPort out) {
    const maxVisited = 80000;
    const maxResults = 3000;
    const base = '/storage/emulated/0';
    final priority = <(String, int)>[
      ('$base/Download', 10),
      ('$base/Documents', 10),
      ('$base/Android/media/com.whatsapp/WhatsApp/Media', 6),
      ('$base/Android/media/com.whatsapp.w4b/WhatsApp Business/Media', 6),
      ('$base/Telegram', 6),
      ('$base/Bluetooth', 4),
      ('$base/DCIM', 3),
    ];
    final scanned = <String>{};
    final batch = <_DocEntry>[];
    final clock = Stopwatch()..start();
    var visited = 0;
    var found = 0;

    void flush() {
      if (batch.isEmpty) return;
      out.send(List<_DocEntry>.of(batch));
      batch.clear();
      clock.reset();
    }

    void walk(String rootPath, int maxDepth) {
      final root = Directory(rootPath);
      if (!root.existsSync()) return;
      final stack = <(Directory, int)>[(root, 0)];
      while (stack.isNotEmpty) {
        final (dir, depth) = stack.removeLast();
        if (scanned.contains(dir.path) && dir.path != rootPath) continue;
        List<FileSystemEntity> entries;
        try {
          entries = dir.listSync(followLinks: false);
        } catch (_) {
          continue;
        }
        for (final e in entries) {
          if (found >= maxResults || visited >= maxVisited) return;
          final path = e.path;
          final name = path.substring(path.lastIndexOf('/') + 1);
          if (e is Directory) {
            if (name.startsWith('.')) continue;
            if (path.endsWith('/Android/data') ||
                path.endsWith('/Android/obb')) {
              continue;
            }
            if (depth < maxDepth) stack.add((e, depth + 1));
          } else if (e is File) {
            visited++;
            if (name.startsWith('.') || !_isDocument(name)) continue;
            try {
              final stat = e.statSync();
              batch.add(
                _DocEntry(
                  path: path,
                  name: name,
                  size: stat.size,
                  modified: stat.modified,
                ),
              );
              found++;
              if (batch.length >= 25 || clock.elapsedMilliseconds > 250) {
                flush();
              }
            } catch (_) {}
          }
        }
      }
    }

    for (final (path, depth) in priority) {
      walk(path, depth);
      scanned.add(path);
      flush();
    }
    walk(base, 12);
    flush();
    out.send(null);
  }

  static const _extensions = <String>{
    'pdf',
    'doc',
    'docx',
    'xls',
    'xlsx',
    'ppt',
    'pptx',
    'csv',
    'txt',
    'rtf',
    'odt',
    'ods',
    'odp',
    'epub',
    'zip',
    'rar',
    '7z',
  };

  static String _extOf(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  static bool _isDocument(String name) => _extensions.contains(_extOf(name));

  static _DocFilter _categoryOf(String name) {
    switch (_extOf(name)) {
      case 'pdf':
        return _DocFilter.pdf;
      case 'doc':
      case 'docx':
      case 'odt':
      case 'rtf':
        return _DocFilter.word;
      case 'xls':
      case 'xlsx':
      case 'csv':
      case 'ods':
        return _DocFilter.sheet;
      case 'ppt':
      case 'pptx':
      case 'odp':
        return _DocFilter.slides;
      case 'zip':
      case 'rar':
      case '7z':
        return _DocFilter.archive;
      default:
        return _DocFilter.other;
    }
  }

  static String _filterLabel(_DocFilter f) {
    switch (f) {
      case _DocFilter.all:
        return 'All';
      case _DocFilter.pdf:
        return 'PDF';
      case _DocFilter.word:
        return 'Word';
      case _DocFilter.sheet:
        return 'Sheets';
      case _DocFilter.slides:
        return 'Slides';
      case _DocFilter.archive:
        return 'Archives';
      case _DocFilter.other:
        return 'Other';
    }
  }

  List<_DocEntry> get _filtered {
    final q = _query.trim().toLowerCase();
    // Return cached list when nothing changed (avoids re-sorting on
    // every rebuild while scan batches arrive — v2.6.1).
    if (_filteredCache != null &&
        q == _lastQuery &&
        _filter == _lastFilter &&
        _sort == _lastSort) {
      return _filteredCache!;
    }
    final list = _docs.where((d) {
      if (_filter != _DocFilter.all && _categoryOf(d.name) != _filter) {
        return false;
      }
      return q.isEmpty || d.name.toLowerCase().contains(q);
    }).toList();
    switch (_sort) {
      case _DocSort.newest:
        list.sort((a, b) => b.modified.compareTo(a.modified));
        break;
      case _DocSort.name:
        list.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        break;
      case _DocSort.size:
        list.sort((a, b) => b.size.compareTo(a.size));
        break;
    }
    _filteredCache = list;
    _lastQuery = q;
    _lastFilter = _filter;
    _lastSort = _sort;
    return list;
  }

  /// System-picker fallback for a file the scan did not find.
  Future<void> _browseFiles() async {
    final picked = await FilePicker.pickFile();
    if (picked == null || picked.path == null || !mounted) return;
    Navigator.pop(context, picked.path!);
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String _formatDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static (IconData, Color) _typeIcon(String name) {
    switch (_categoryOf(name)) {
      case _DocFilter.pdf:
        return (Icons.picture_as_pdf_rounded, Colors.red);
      case _DocFilter.sheet:
        return (Icons.table_chart_rounded, Colors.green);
      case _DocFilter.slides:
        return (Icons.slideshow_rounded, Colors.orange);
      case _DocFilter.word:
        return (Icons.article_rounded, Colors.blue);
      case _DocFilter.archive:
        return (Icons.archive_rounded, Colors.purple);
      default:
        return _extOf(name) == 'epub'
            ? (Icons.menu_book_rounded, Colors.teal)
            : (Icons.description_rounded, Colors.grey);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Documents'),
        leading: IconButton(
          icon: const Icon(Icons.close_rounded),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          PopupMenuButton<_DocSort>(
            icon: const Icon(Icons.sort_rounded),
            tooltip: 'Sort',
            initialValue: _sort,
            onSelected: (s) => setState(() => _sort = s),
            itemBuilder: (_) => const [
              PopupMenuItem(value: _DocSort.newest, child: Text('Newest')),
              PopupMenuItem(value: _DocSort.name, child: Text('Name')),
              PopupMenuItem(value: _DocSort.size, child: Text('Size')),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                hintText: 'Search documents',
                prefixIcon: Icon(Icons.search_rounded),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(24)),
                ),
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          if (_scanning) const LinearProgressIndicator(minHeight: 2),
          if (!_needsAllFiles && !_loading)
            SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: _DocFilter.values.length,
                separatorBuilder: (context, index) => const SizedBox(width: 8),
                itemBuilder: (context, i) {
                  final f = _DocFilter.values[i];
                  return ChoiceChip(
                    label: Text(_filterLabel(f)),
                    selected: _filter == f,
                    onSelected: (_) => setState(() => _filter = f),
                  );
                },
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: BuraqPillButton(
              icon: Icons.folder_open_rounded,
              label: 'Browse files…',
              onPressed: _browseFiles,
              variant: BuraqPillVariant.neutral,
              fullWidth: true,
            ),
          ),
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_needsAllFiles) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.folder_special_rounded, size: 48),
              const SizedBox(height: 12),
              const Text(
                'To list the documents on this phone, Tabut needs '
                '"All files access". Turn it on in the next screen, '
                'then come back.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              BuraqPillButton(
                icon: Icons.lock_open_rounded,
                label: 'Allow file access',
                onPressed: _openAllFilesSettings,
                variant: BuraqPillVariant.primary,
              ),
              const SizedBox(height: 8),
              BuraqPillButton(
                icon: Icons.refresh_rounded,
                label: 'Check again',
                onPressed: _start,
                variant: BuraqPillVariant.neutral,
              ),
            ],
          ),
        ),
      );
    }
    final docs = _filtered;
    if (docs.isEmpty && _scanning) {
      return const Center(child: Text('Searching your phone…'));
    }
    if (docs.isEmpty) {
      return RefreshIndicator(
        onRefresh: _scan,
        child: ListView(
          children: const [
            SizedBox(height: 120),
            Center(child: Text('No documents found.')),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _scan,
      child: ListView.builder(
        itemCount: docs.length,
        itemExtent: 64,
        itemBuilder: (context, i) {
          final doc = docs[i];
          final (icon, color) = _typeIcon(doc.name);
          return ListTile(
            leading: Icon(icon, color: color),
            title: Text(
              doc.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${_formatSize(doc.size)} • ${_formatDate(doc.modified)}',
            ),
            onTap: () => Navigator.pop(context, doc.path),
          );
        },
      ),
    );
  }
}

/// One document found by the scan: path + display data, so the
/// list never stats the file again per rebuild. Plain fields only
/// — it is sent back from the scan isolate.
class _DocEntry {
  const _DocEntry({
    required this.path,
    required this.name,
    required this.size,
    required this.modified,
  });

  final String path;
  final String name;
  final int size;
  final DateTime modified;
}
