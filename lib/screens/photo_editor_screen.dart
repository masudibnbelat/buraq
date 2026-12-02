// Location: lib/screens/photo_editor_screen.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path_provider/path_provider.dart';

import '../widgets/responsive.dart';
import 'drawing_screen.dart';

/// What the editor returns: the file to send (the original path,
/// or the marked-up copy when the user drew on the photo) + the
/// caption. Null = cancelled.
typedef PhotoEditResult = ({String path, String caption});

/// Photo preview before sending (v1.4.2): the REAL picked photo
/// with an optional caption — the original gallery file is never
/// changed. Send now lives at the BOTTOM as a round blue button
/// next to the caption (it used to sit in the top bar), and the
/// photo can be marked up first: pen / eraser / colours / undo,
/// drawn straight on the picture, smooth Bézier strokes like the
/// Drawing screen. Sending flattens photo + marks into one PNG.
class PhotoEditorScreen extends StatefulWidget {
  const PhotoEditorScreen({super.key, required this.imagePath});
  final String imagePath;

  @override
  State<PhotoEditorScreen> createState() => _PhotoEditorScreenState();
}

class _PhotoEditorScreenState extends State<PhotoEditorScreen> {
  final _caption = TextEditingController();
  final GlobalKey _shotKey = GlobalKey();
  final List<DrawStroke> _strokes = [];
  final List<DrawStroke> _redo = [];
  DrawStroke? _current;
  Color _color = Colors.red;
  double _width = 4;
  bool _eraser = false;
  bool _marking = true;
  bool _sending = false;

  static const _colors = [
    Colors.red,
    Colors.white,
    Colors.black,
    Colors.blue,
    Colors.green,
    Colors.yellow,
    Colors.purple,
  ];

  @override
  void dispose() {
    _caption.dispose();
    super.dispose();
  }

  void _undo() {
    if (_strokes.isEmpty) return;
    setState(() => _redo.add(_strokes.removeLast()));
  }

  void _redoStroke() {
    if (_redo.isEmpty) return;
    setState(() => _strokes.add(_redo.removeLast()));
  }

  Future<void> _send() async {
    if (_sending) return;
    setState(() => _sending = true);
    try {
      // No marks: send the original file untouched.
      if (_strokes.isEmpty && _current == null) {
        if (mounted) {
          Navigator.pop(context, (
            path: widget.imagePath,
            caption: _caption.text.trim(),
          ));
        }
        return;
      }
      final boundary =
          _shotKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: 2.0);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) return;
      final dir = await getApplicationDocumentsDirectory();
      final out = File(
        '${dir.path}/media/marked_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await out.create(recursive: true);
      await out.writeAsBytes(bytes.buffer.asUint8List());
      if (mounted) {
        Navigator.pop(context, (path: out.path, caption: _caption.text.trim()));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not send photo: $e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Send photo'),
        leading: IconButton(
          icon: const Icon(Icons.close_rounded),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: GestureDetector(
                      // Smooth + fast: only rebuild when the finger
                      // actually moved — raw touch events fire many
                      // near-duplicate points.
                      onPanStart: _marking
                          ? (d) {
                              setState(
                                () => _current = DrawStroke(
                                  [d.localPosition],
                                  _eraser ? Colors.white : _color,
                                  _width,
                                  _eraser,
                                ),
                              );
                            }
                          : null,
                      onPanUpdate: _marking
                          ? (d) {
                              final current = _current;
                              if (current == null) return;
                              if ((d.localPosition - current.points.last)
                                      .distance <
                                  2) {
                                return;
                              }
                              setState(
                                () => current.points.add(d.localPosition),
                              );
                            }
                          : null,
                      onPanEnd: _marking
                          ? (_) {
                              if (_current != null) {
                                setState(() {
                                  _strokes.add(_current!);
                                  _current = null;
                                  _redo.clear();
                                });
                              }
                            }
                          : null,
                      child: RepaintBoundary(
                        key: _shotKey,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.file(
                              File(widget.imagePath),
                              fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) => const Center(
                                child: Text('Could not load this photo.'),
                              ),
                            ),
                            CustomPaint(
                              size: Size.infinite,
                              painter: _MarkPainter([
                                ..._strokes,
                                if (_current != null) _current!,
                              ]),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Mark toolbar: pen / eraser toggle, colours, undo, redo,
          // clear. The pen is on by default — tap the pen again to
          // turn marking off and just look at the photo.
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(
                      Icons.brush_rounded,
                      color: _marking && !_eraser ? scheme.primary : null,
                    ),
                    tooltip: 'Pen — tap to turn marking on / off',
                    onPressed: () => setState(() {
                      _marking = !_marking || _eraser;
                      _eraser = false;
                    }),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.auto_fix_normal_rounded,
                      color: _eraser ? scheme.primary : null,
                    ),
                    tooltip: 'Eraser',
                    onPressed: () => setState(() {
                      _eraser = true;
                      _marking = true;
                    }),
                  ),
                  IconButton(
                    icon: const Icon(Icons.undo_rounded),
                    tooltip: 'Undo',
                    onPressed: _strokes.isEmpty ? null : _undo,
                  ),
                  IconButton(
                    icon: const Icon(Icons.redo_rounded),
                    tooltip: 'Redo',
                    onPressed: _redo.isEmpty ? null : _redoStroke,
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline_rounded),
                    tooltip: 'Clear marks',
                    onPressed: _strokes.isEmpty && _current == null
                        ? null
                        : () => setState(() {
                            _strokes.clear();
                            _redo.clear();
                            _current = null;
                          }),
                  ),
                  const SizedBox(width: 4),
                  for (final c in _colors)
                    GestureDetector(
                      onTap: () => setState(() {
                        _color = c;
                        _eraser = false;
                        _marking = true;
                      }),
                      child: Container(
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: c,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _color == c && !_eraser
                                ? scheme.primary
                                : Colors.grey,
                            width: 2,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // Bottom row: caption + round Send button (v1.4.2 — the
          // Send button moved down here from the top bar).
          Padding(
            padding: EdgeInsets.fromLTRB(
              Responsive.horizontalPadding(context),
              0,
              Responsive.horizontalPadding(context),
              16,
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _caption,
                    decoration: const InputDecoration(
                      hintText: 'Add a caption (optional)',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.all(Radius.circular(24)),
                      ),
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                    ),
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _sending ? null : _send,
                  style: FilledButton.styleFrom(
                    shape: const CircleBorder(),
                    padding: const EdgeInsets.all(12),
                    minimumSize: const Size(48, 48),
                  ),
                  child: _sending
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_rounded, size: 22),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Smooth strokes (same quadratic-Bézier path as the Drawing
/// screen): a curve through the midpoint of each point pair, so
/// fast strokes come out curved instead of jagged.
class _MarkPainter extends CustomPainter {
  _MarkPainter(this.strokes);
  final List<DrawStroke> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in strokes) {
      final paint = Paint()
        ..color = s.color
        ..strokeWidth = s.width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke
        // Eraser truly erases: BlendMode.clear punches through the
        // composited photo inside the RepaintBoundary instead of
        // painting white over it.
        ..blendMode = s.isEraser ? BlendMode.clear : BlendMode.srcOver;
      final points = s.points;
      if (points.isEmpty) continue;
      if (points.length == 1) {
        canvas.drawCircle(
          points.first,
          s.width / 2,
          paint..style = PaintingStyle.fill,
        );
        continue;
      }
      final path = Path()..moveTo(points.first.dx, points.first.dy);
      for (var i = 1; i < points.length - 1; i++) {
        final mid = Offset(
          (points[i].dx + points[i + 1].dx) / 2,
          (points[i].dy + points[i + 1].dy) / 2,
        );
        path.quadraticBezierTo(points[i].dx, points[i].dy, mid.dx, mid.dy);
      }
      path.lineTo(points.last.dx, points.last.dy);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(_MarkPainter old) => true;
}
