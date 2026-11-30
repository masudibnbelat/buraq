import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path_provider/path_provider.dart';
import '../widgets/responsive.dart';

class DrawStroke {
  DrawStroke(this.points, this.color, this.width, this.isEraser);
  final List<Offset> points;
  final Color color;
  final double width;
  final bool isEraser;
}

/// Blank canvas drawing. Send flattens the canvas to a REAL PNG file
/// (RepaintBoundary) and returns its path — the chat shows a real
/// image preview of the drawing, not a placeholder.
class DrawingScreen extends StatefulWidget {
  const DrawingScreen({super.key});

  @override
  State<DrawingScreen> createState() => _DrawingScreenState();
}

class _DrawingScreenState extends State<DrawingScreen> {
  final List<DrawStroke> _strokes = [];
  final List<DrawStroke> _redo = [];
  final GlobalKey _canvasKey = GlobalKey();
  Color _color = Colors.black;
  double _width = 4;
  bool _eraser = false;
  bool _darkBg = false;
  DrawStroke? _current;
  bool _sending = false;

  /// Render the canvas to PNG bytes, save to the app documents dir,
  /// and pop with the file path. Returns null when there is nothing
  /// to send (blank canvas).
  Future<void> _sendDrawing() async {
    if (_strokes.isEmpty && _current == null) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Draw something first.')));
      return;
    }
    if (_sending) return;
    setState(() => _sending = true);
    try {
      final boundary = _canvasKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: 2.0);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) return;
      final dir = await getApplicationDocumentsDirectory();
      final drawings = Directory('${dir.path}/drawings');
      await drawings.create(recursive: true);
      final path =
          '${drawings.path}/drawing_${DateTime.now().millisecondsSinceEpoch}.png';
      await File(path).writeAsBytes(bytes.buffer.asUint8List());
      if (mounted) Navigator.pop(context, path);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not save the drawing: $e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  static const _colors = [Colors.black, Colors.red, Colors.blue, Colors.green, Colors.orange, Colors.purple, Colors.white];

  void _undo() {
    if (_strokes.isEmpty) return;
    setState(() => _redo.add(_strokes.removeLast()));
  }

  void _redoStroke() {
    if (_redo.isEmpty) return;
    setState(() => _strokes.add(_redo.removeLast()));
  }

  @override
  Widget build(BuildContext context) {
    // Responsive: 4 AppBar actions + title overflow a 360px phone.
    // Below 400px background/clear move into the overflow menu.
    final narrow = Responsive.widthOf(context) < 400;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Drawing'),
        actions: [
          IconButton(icon: const Icon(Icons.undo), tooltip: 'Undo', onPressed: _undo),
          IconButton(icon: const Icon(Icons.redo), tooltip: 'Redo', onPressed: _redoStroke),
          if (!narrow) ...[
            IconButton(
              icon: Icon(_darkBg ? Icons.light_mode : Icons.dark_mode),
              tooltip: 'Background white / black',
              onPressed: () => setState(() => _darkBg = !_darkBg),
            ),
            IconButton(icon: const Icon(Icons.delete), tooltip: 'Clear', onPressed: () => setState(() { _strokes.clear(); _redo.clear(); })),
          ],
          if (narrow)
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'bg') setState(() => _darkBg = !_darkBg);
                if (v == 'clear') setState(() { _strokes.clear(); _redo.clear(); });
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'bg', child: Text('Background white / black')),
                PopupMenuItem(value: 'clear', child: Text('Clear drawing')),
              ],
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: GestureDetector(
              onPanStart: (d) {
                setState(() => _current = DrawStroke([d.localPosition], _eraser ? (_darkBg ? Colors.black : Colors.white) : _color, _width, _eraser));
              },
              onPanUpdate: (d) => setState(() => _current?.points.add(d.localPosition)),
              onPanEnd: (_) {
                if (_current != null) {
                  setState(() { _strokes.add(_current!); _current = null; _redo.clear(); });
                }
              },
              child: RepaintBoundary(
                key: _canvasKey,
                child: Container(
                  color: _darkBg ? Colors.black : Colors.white,
                  child: CustomPaint(
                    size: Size.infinite,
                    painter: _DrawingPainter([..._strokes, if (_current != null) _current!]),
                  ),
                ),
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              children: [
                // Responsive: the long 'Text / Emoji' label used to
                // squeeze the brush-size slider on a 360px phone. It
                // is now a caption under the slider row.
                Row(
                  children: [
                    IconButton(icon: Icon(Icons.brush, color: _eraser ? null : Theme.of(context).colorScheme.primary), tooltip: 'Pen / brush', onPressed: () => setState(() => _eraser = false)),
                    IconButton(icon: Icon(Icons.auto_fix_normal, color: _eraser ? Theme.of(context).colorScheme.primary : null), tooltip: 'Eraser', onPressed: () => setState(() => _eraser = true)),
                    Expanded(
                      child: Slider(value: _width, min: 1, max: 20, onChanged: (v) => setState(() => _width = v)),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                // Responsive: 7 colour dots + 2 buttons + Send used to
                // overflow a 360px phone (~490px). Colours scroll
                // horizontally and Send shrinks to fit instead.
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: _colors.map((c) => GestureDetector(
                                onTap: () => setState(() { _color = c; _eraser = false; }),
                                child: Container(margin: const EdgeInsets.symmetric(horizontal: 4), width: 28, height: 28, decoration: BoxDecoration(color: c, shape: BoxShape.circle, border: Border.all(color: _color == c ? Theme.of(context).colorScheme.primary : Colors.grey, width: 2))),
                              )).toList(),
                        ),
                      ),
                    ),
                    Flexible(
                      child: FittedBox(
                        child: FilledButton.icon(
                            onPressed: _sending ? null : _sendDrawing,
                            icon: const Icon(Icons.send),
                            label: Text(_sending ? 'Saving…' : 'Send as image')),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DrawingPainter extends CustomPainter {
  _DrawingPainter(this.strokes);
  final List<DrawStroke> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in strokes) {
      final paint = Paint()
        ..color = s.color
        ..strokeWidth = s.width
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      for (var i = 0; i < s.points.length - 1; i++) {
        canvas.drawLine(s.points[i], s.points[i + 1], paint);
      }
      if (s.points.length == 1) canvas.drawCircle(s.points.first, s.width / 2, paint..style = PaintingStyle.fill);
    }
  }

  @override
  bool shouldRepaint(_DrawingPainter old) => true;
}
