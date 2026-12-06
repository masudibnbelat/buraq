// Location: lib/screens/document_picker_screen.dart
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';

import '../widgets/pill_button.dart';

/// Document Manager: lists ALL documents on the phone in one
/// list (like the photo / video gallery panels), instead of
/// only opening the system file picker.
///
/// The user taps "Document" in the chat attachments sheet and
/// lands here. Tapping a row picks that file at once; the
/// "Browse files…" button falls back to the system picker for
/// a file the scan did not find.
///
/// Returns the picked file's absolute path via
/// `Navigator.pop(context, path)` (a String), or null when
/// cancelled / back. No sending logic lives here — the caller
/// (chat screen) copies / sends the returned path.
///
/// Scan: Download + Documents, recursively, plus the WhatsApp
/// Documents folder shallow (depth 2) when it exists. Hidden
/// folders (name starts with '.') and Android/data are skipped.
/// Bounded: at most 3000 files visited, at most 500 results,
/// newest first by modified date.
///
/// Permission: photo_manager's requestPermissionExtend — on
/// Android 12 that asks for READ_EXTERNAL_STORAGE, which is
/// what lets the scan read the public folders. No new
/// permissions, no platform channels.
class DocumentPickerScreen extends StatefulWidget {
  const DocumentPickerScreen({super.key});

  @override
  State<DocumentPickerScreen> createState() => _DocumentPickerScreenState();
}

class _DocumentPickerScreenState extends State<DocumentPickerScreen> {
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

  static const _maxVisited = 3000;
  static const _maxResults = 500;

  static const _roots = <({String path, int maxDepth})>[
    (path: '/storage/emulated/0/Download', maxDepth: 10),
    (path: '/storage/emulated/0/Documents', maxDepth: 10),
    (
      path:
          '/storage/emulated/0/Android/media/com.whatsapp.WhatsApp/WhatsApp/Media/WhatsApp Documents',
      maxDepth: 2,
    ),
  ];

  final _search = TextEditingController();
  final List<_DocEntry> _docs = [];
  bool _loading = true;
  bool _noAccess = false;
  String _query = '';
  int _visited = 0;

  @override
  void initState() {
    super.initState();
    _requestAndScan();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _requestAndScan() async {
    setState(() {
      _loading = true;
      _noAccess = false;
    });
    final state = await PhotoManager.requestPermissionExtend();
    if (!mounted) return;
    if (!state.hasAccess) {
      setState(() {
        _loading = false;
        _noAccess = true;
      });
      return;
    }
    await _scan();
    if (mounted) setState(() => _loading = false);
  }

  /// Scan the roots, bounded by [_maxVisited] files visited and
  /// [_maxResults] documents kept. Hidden folders and
  /// Android/data are never descended into.
  Future<void> _scan() async {
    final found = <_DocEntry>[];
    _visited = 0;
    for (final root in _roots) {
      final dir = Directory(root.path);
      if (!await dir.exists()) continue;
      await _scanDir(dir, 0, root.maxDepth, found);
      if (_visited >= _maxVisited || found.length >= _maxResults) break;
    }
    found.sort((a, b) => b.modified.compareTo(a.modified));
    if (!mounted) return;
    setState(() {
      _docs
        ..clear()
        ..addAll(found);
    });
  }

  /// Recursive scan of one folder. [depth] is the folder's depth
  /// below its root (0 = the root itself); subfolders are only
  /// descended into while [depth] < [maxDepth]. [_visited] counts
  /// every file seen, so the scan stops at [_maxVisited].
  Future<void> _scanDir(
    Directory dir,
    int depth,
    int maxDepth,
    List<_DocEntry> out,
  ) async {
    List<FileSystemEntity> entries;
    try {
      entries = await dir.list(followLinks: false).toList();
    } catch (_) {
      return;
    }
    for (final entry in entries) {
      if (out.length >= _maxResults || _visited >= _maxVisited) return;
      final name = entry.path.split('/').last;
      if (entry is Directory) {
        if (name.startsWith('.')) continue;
        // Skip Android/data (app-private data, never documents).
        if (name == 'data' && entry.path.contains('/Android/data')) continue;
        if (depth < maxDepth) {
          await _scanDir(entry, depth + 1, maxDepth, out);
          if (out.length >= _maxResults || _visited >= _maxVisited) return;
        }
      } else if (entry is File) {
        _visited++;
        if (_isDocument(name)) {
          try {
            final stat = await entry.stat();
            out.add(
              _DocEntry(
                path: entry.path,
                name: name,
                size: stat.size,
                modified: stat.modified,
              ),
            );
          } catch (_) {
            // Unreadable file — skip it, keep scanning.
          }
        }
      }
    }
  }

  static bool _isDocument(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return false;
    return _extensions.contains(name.substring(dot + 1).toLowerCase());
  }

  List<_DocEntry> get _filtered {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _docs;
    return _docs.where((d) => d.name.toLowerCase().contains(q)).toList();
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

  /// Icon + colour for one extension, per the spec.
  static (IconData, Color) _typeIcon(String name) {
    final dot = name.lastIndexOf('.');
    final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
    switch (ext) {
      case 'pdf':
        return (Icons.picture_as_pdf_rounded, Colors.red);
      case 'xls':
      case 'xlsx':
      case 'csv':
        return (Icons.table_chart_rounded, Colors.green);
      case 'ppt':
      case 'pptx':
        return (Icons.slideshow_rounded, Colors.orange);
      case 'doc':
      case 'docx':
      case 'txt':
      case 'rtf':
      case 'odt':
        return (Icons.article_rounded, Colors.blue);
      case 'zip':
      case 'rar':
      case '7z':
        return (Icons.archive_rounded, Colors.purple);
      case 'epub':
        return (Icons.menu_book_rounded, Colors.teal);
      default:
        return (Icons.description_rounded, Colors.grey);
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
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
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
    if (_noAccess) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Allow file access to list the documents on this phone.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              BuraqPillButton(
                icon: Icons.refresh_rounded,
                label: 'Try again',
                onPressed: _requestAndScan,
                variant: BuraqPillVariant.primary,
              ),
              const SizedBox(height: 8),
              BuraqPillButton(
                icon: Icons.settings_rounded,
                label: 'Open Settings',
                onPressed: PhotoManager.openSetting,
                variant: BuraqPillVariant.neutral,
              ),
            ],
          ),
        ),
      );
    }
    final docs = _filtered;
    if (docs.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'No documents found on this phone.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: docs.length,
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
    );
  }
}

/// One document found by the scan: path + display data, so the
/// list never stats the file again per rebuild.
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
