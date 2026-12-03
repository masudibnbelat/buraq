// Location: lib/widgets/chat_sheets.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/models.dart';
import '../services/chat_pins.dart';
import '../services/local_db.dart';
import '../theme/app_theme.dart';
import '../utils/links.dart';
import 'common.dart';
import 'responsive.dart';
import '../screens/image_viewer.dart';

// Location: lib/widgets/chat_sheets.dart

/// Pinned-messages + Media-and-Files modals (v1.6.23), shared by
/// ProfileScreen (1-1) and GroupInfoScreen so both profiles show
/// the same sheets. Style is the app's New-chat sheet: radius-28
/// top, drag handle, % sizes, big cards.

const _weekdayNames = <String>[
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

const _monthNames = <String>[
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// "Today" / "Yesterday" / "Wednesday, 3 Dec 2026" — date AND
/// day name, as the user asked.
String dayHeaderLabel(DateTime d) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(d.year, d.month, d.day);
  final diff = today.difference(day).inDays;
  if (diff == 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  return '${_weekdayNames[d.weekday - 1]}, ${d.day} ${_monthNames[d.month - 1]} ${d.year}';
}

/// "11:24 PM" clock label.
String clockLabel(DateTime d) {
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final ampm = d.hour < 12 ? 'AM' : 'PM';
  return '$h:${d.minute.toString().padLeft(2, '0')} $ampm';
}

String _formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _formatDuration(int seconds) {
  final min = seconds ~/ 60;
  final sec = seconds % 60;
  return '$min:${sec.toString().padLeft(2, '0')}';
}

/// The shared sheet chrome: radius-28 top, drag handle, title
/// row with a close button.
Widget _sheetChrome(
  BuildContext context, {
  required String title,
  required Widget child,
  double heightFactor = 0.75,
}) {
  final scheme = Theme.of(context).colorScheme;
  return SafeArea(
    top: false,
    child: SizedBox(
      height: MediaQuery.of(context).size.height * heightFactor,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          Responsive.wPct(context, 0.05),
          Responsive.hPct(context, 0.012),
          Responsive.wPct(context, 0.05),
          Responsive.hPct(context, 0.025),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.016)),
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  tooltip: 'Close',
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            SizedBox(height: Responsive.hPct(context, 0.008)),
            Expanded(child: child),
          ],
        ),
      ),
    ),
  );
}

Future<T?> _showSheet<T>(
  BuildContext context, {
  required String title,
  required Widget child,
  double heightFactor = 0.75,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => _sheetChrome(
      ctx,
      title: title,
      heightFactor: heightFactor,
      child: child,
    ),
  );
}

// -- Pinned messages ---------------------------------------------------

/// Pinned-messages modal (v1.6.23). Returns the tapped message's
/// id so the caller can close the profile and scroll the chat to
/// it, or null when dismissed / unpinned-only. Unavailable pins
/// (message deleted or expired) show greyed out and never crash.
Future<String?> showPinnedMessagesSheet(
  BuildContext context, {
  required String chatId,
  String? groupId,
  required bool isGroup,
}) async {
  final pins = await ChatPins.load(chatId, groupId: groupId);
  if (!context.mounted) return null;
  // Availability check + prune: a pin whose message is gone
  // (deleted for everyone, disappearing expiry) drops out of
  // the list for real instead of lingering forever.
  final existing = <String>{};
  for (final p in pins.pins) {
    final m = await LocalDb.instance.getMessage(p.messageId);
    if (m != null && m.deletedBy == null) existing.add(p.messageId);
  }
  await pins.removeMissing(existing);
  if (!context.mounted) return null;
  return _showSheet<String>(
    context,
    title: 'Pinned messages',
    child: _PinnedList(pins: pins, isGroup: isGroup, existing: existing),
  );
}

class _PinnedList extends StatefulWidget {
  const _PinnedList({
    required this.pins,
    required this.isGroup,
    required this.existing,
  });

  final ChatPins pins;
  final bool isGroup;
  final Set<String> existing;

  @override
  State<_PinnedList> createState() => _PinnedListState();
}

class _PinnedListState extends State<_PinnedList> {
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pins = widget.pins.pins;
    if (pins.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.push_pin_outlined,
              size: 48,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text(
              'No pinned messages yet.',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 15),
            ),
            const SizedBox(height: 4),
            Text(
              'Long-press a message and tap Pin to add one.',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
            ),
          ],
        ),
      );
    }
    return ListView.separated(
      itemCount: pins.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final p = pins[i];
        final available = widget.existing.contains(p.messageId);
        return SlideFadeIn(
          delay: Duration(milliseconds: 40 * i),
          child: Material(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(20),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: available
                  ? () => Navigator.pop(context, p.messageId)
                  : null,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: Responsive.wPct(context, 0.04),
                  vertical: Responsive.hPct(context, 0.016),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: AppColors.appBlue.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.push_pin_rounded,
                        size: 20,
                        color: AppColors.appBlue,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            available ? p.text : 'Message no longer available',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              color: available
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant,
                              fontStyle: available
                                  ? FontStyle.normal
                                  : FontStyle.italic,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${p.by} • ${dayHeaderLabel(p.time)}, ${clockLabel(p.time)}',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      tooltip: 'Unpin',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () async {
                        await widget.pins.unpin(p.messageId);
                        if (mounted) setState(() {});
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// -- Media and Files ----------------------------------------------------

/// Media-and-Files modal (v1.6.23): 4 tabs — Photos, Videos,
/// Documents, Links — showing only THIS chat's items, grouped
/// under date + day headers. Items are paged out of local SQLite
/// (200 rows a page, newest first) and collected per tab until
/// 200 matches or history runs out, so a long chat never loads
/// its whole history into memory.
Future<void> showMediaFilesSheet(
  BuildContext context, {
  required String chatId,
}) {
  return _showSheet<void>(
    context,
    title: 'Media and Files',
    heightFactor: 0.85,
    child: _MediaFilesSheet(chatId: chatId),
  );
}

enum _MediaTab { photos, videos, documents, links }

/// Collect up to [want] messages of this chat matching [match],
/// newest first, paging through SQLite 200 rows at a time.
Future<List<ChatMessage>> _collectMedia(
  String chatId,
  bool Function(ChatMessage) match, {
  int want = 200,
}) async {
  final out = <ChatMessage>[];
  int? beforeMs;
  var guard = 0;
  while (out.length < want && guard < 25) {
    guard++;
    final page = await LocalDb.instance.loadMessages(
      chatId,
      limit: 200,
      beforeMs: beforeMs,
    );
    if (page.isEmpty) break;
    for (final m in page) {
      if (match(m)) out.add(m);
      if (out.length >= want) break;
    }
    if (page.length < 200) break;
    // Page is oldest-first, so page.first is the oldest row seen.
    beforeMs = page.first.time.millisecondsSinceEpoch;
  }
  out.sort((a, b) => b.time.compareTo(a.time));
  return out;
}

bool _isMedia(ChatMessage m, _MediaTab tab) {
  if (m.deletedBy != null || m.kind == MessageKind.system) return false;
  return switch (tab) {
    _MediaTab.photos =>
      m.kind == MessageKind.image || m.kind == MessageKind.drawing,
    _MediaTab.videos => m.kind == MessageKind.video,
    _MediaTab.documents => m.kind == MessageKind.document,
    _MediaTab.links => messageHasLink(m.text),
  };
}

class _MediaFilesSheet extends StatefulWidget {
  const _MediaFilesSheet({required this.chatId});

  final String chatId;

  @override
  State<_MediaFilesSheet> createState() => _MediaFilesSheetState();
}

class _MediaFilesSheetState extends State<_MediaFilesSheet>
    with SingleTickerProviderStateMixin {
  static const _tabs = <(_MediaTab, String, IconData)>[
    (_MediaTab.photos, 'Photos', Icons.photo_rounded),
    (_MediaTab.videos, 'Videos', Icons.videocam_rounded),
    (_MediaTab.documents, 'Documents', Icons.description_rounded),
    (_MediaTab.links, 'Links', Icons.link_rounded),
  ];

  late final TabController _tabController;
  final _items = <_MediaTab, List<ChatMessage>>{};
  final _loading = <_MediaTab, bool>{};
  final _loaded = <_MediaTab, bool>{};

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: _tabs.length, vsync: this);
    _tabController.addListener(_onTabChanged);
    _loadTab(_MediaTab.photos);
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    if (_tabController.indexIsChanging) return;
    _loadTab(_tabs[_tabController.index].$1);
  }

  Future<void> _loadTab(_MediaTab tab) async {
    if (_loaded[tab] == true || _loading[tab] == true) return;
    setState(() => _loading[tab] = true);
    final items = await _collectMedia(widget.chatId, (m) => _isMedia(m, tab));
    if (!mounted) return;
    setState(() {
      _items[tab] = items;
      _loading[tab] = false;
      _loaded[tab] = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        TabBar(
          controller: _tabController,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          labelColor: AppColors.appBlue,
          unselectedLabelColor: scheme.onSurfaceVariant,
          indicatorColor: AppColors.appBlue,
          tabs: [
            for (final t in _tabs) Tab(icon: Icon(t.$3, size: 20), text: t.$2),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: TabBarView(
            controller: _tabController,
            children: [for (final t in _tabs) _tabBody(t.$1)],
          ),
        ),
      ],
    );
  }

  Widget _tabBody(_MediaTab tab) {
    final scheme = Theme.of(context).colorScheme;
    if (_loading[tab] == true && _items[tab] == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final items = _items[tab] ?? const <ChatMessage>[];
    if (items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_tabs[tab.index].$3, size: 48, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(switch (tab) {
              _MediaTab.photos => 'No photos shared yet.',
              _MediaTab.videos => 'No videos shared yet.',
              _MediaTab.documents => 'No documents shared yet.',
              _MediaTab.links => 'No links shared yet.',
            }, style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 15)),
          ],
        ),
      );
    }
    // Group newest-first items under date + day headers.
    final sections = <String, List<ChatMessage>>{};
    for (final m in items) {
      sections.putIfAbsent(dayHeaderLabel(m.time), () => []).add(m);
    }
    if (tab == _MediaTab.photos) return _photoSections(sections);
    return ListView.builder(
      itemCount: sections.length,
      itemBuilder: (context, i) {
        final day = sections.keys.elementAt(i);
        final dayItems = sections[day]!;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _dayHeader(day),
            for (final m in dayItems) _rowFor(tab, m),
          ],
        );
      },
    );
  }

  Widget _dayHeader(String day) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
      child: Text(
        day,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.bold,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _photoSections(Map<String, List<ChatMessage>> sections) {
    return ListView.builder(
      itemCount: sections.length,
      itemBuilder: (context, i) {
        final day = sections.keys.elementAt(i);
        final dayItems = sections[day]!;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _dayHeader(day),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 6,
                mainAxisSpacing: 6,
              ),
              itemCount: dayItems.length,
              itemBuilder: (context, j) {
                final m = dayItems[j];
                final path = m.filePath;
                final file = path == null ? null : File(path);
                final hasFile = file != null && file.existsSync();
                return GestureDetector(
                  onTap: hasFile
                      ? () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                MediaViewerScreen(message: m, onForward: () {}),
                          ),
                        )
                      : null,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      color: Theme.of(context).colorScheme.surfaceContainerHigh,
                      child: file != null && file.existsSync()
                          ? Image.file(file, fit: BoxFit.cover)
                          : const Center(
                              child: Icon(Icons.broken_image_rounded),
                            ),
                    ),
                  ),
                );
              },
            ),
          ],
        );
      },
    );
  }

  Widget _rowFor(_MediaTab tab, ChatMessage m) {
    final scheme = Theme.of(context).colorScheme;
    final sub = '${dayHeaderLabel(m.time)}, ${clockLabel(m.time)}';
    return switch (tab) {
      _MediaTab.videos => ListTile(
        leading: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
          ),
          child: const Icon(Icons.play_arrow_rounded, size: 26),
        ),
        title: Text(
          (m.fileName != null && m.fileName!.isNotEmpty)
              ? m.fileName!
              : 'Video',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          '${m.durationSec > 0 ? '${_formatDuration(m.durationSec)} • ' : ''}${_formatSize(m.fileSizeBytes)} • $sub',
        ),
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => MediaViewerScreen(message: m, onForward: () {}),
          ),
        ),
      ),
      _MediaTab.documents => ListTile(
        leading: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: AppColors.appBlue.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(
            Icons.description_rounded,
            size: 24,
            color: AppColors.appBlue,
          ),
        ),
        title: Text(
          (m.fileName != null && m.fileName!.isNotEmpty)
              ? m.fileName!
              : 'Document',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          m.filePath != null && File(m.filePath!).existsSync()
              ? '${_formatSize(m.fileSizeBytes)} • $sub'
              : 'Not downloaded on this phone • $sub',
        ),
        onTap: () => _openDocument(m),
      ),
      _MediaTab.links => Builder(
        builder: (context) {
          final urls = extractUrls(m.text);
          final url = urls.isEmpty ? m.text : urls.first;
          return ListTile(
            leading: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: AppColors.appBlue.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                Icons.link_rounded,
                size: 24,
                color: AppColors.appBlue,
              ),
            ),
            title: Text(
              url,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppColors.appBlue),
            ),
            subtitle: Text(
              m.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Text(
              clockLabel(m.time),
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            onTap: () => _openLink(url),
          );
        },
      ),
      _MediaTab.photos => const SizedBox.shrink(),
    };
  }

  Future<void> _openLink(String rawUrl) async {
    final uri = Uri.tryParse(normalizeUrl(rawUrl));
    if (uri == null) return;
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        if (mounted) showInfoSnack(context, 'Could not open this link.');
      }
    } catch (_) {
      if (mounted) showInfoSnack(context, 'Could not open this link.');
    }
  }

  Future<void> _openDocument(ChatMessage m) async {
    final path = m.filePath;
    if (path == null || !File(path).existsSync()) {
      if (mounted) {
        showInfoSnack(context, 'File is not downloaded on this phone.');
      }
      return;
    }
    try {
      final result = await OpenFilex.open(path);
      if (result.type != ResultType.done && mounted) {
        showInfoSnack(
          context,
          result.type == ResultType.noAppToOpen
              ? 'No app on this phone can open this file.'
              : 'Could not open this file.',
        );
      }
    } catch (_) {
      if (mounted) showInfoSnack(context, 'Could not open this file.');
    }
  }
}
