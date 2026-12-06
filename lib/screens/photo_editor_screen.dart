// Location: lib/screens/photo_editor_screen.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../widgets/pill_button.dart';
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
/// Crop (v1.4.36, auto-apply v2.5.9): the crop tool frames the
/// photo — drag a corner to resize, drag inside to move, pick an
/// aspect (Free / 1:1 / 4:3 / 16:9). There is NO Apply button any
/// more: the frame just stays pending (Done leaves crop mode and
/// keeps it, Cancel drops it) and Send crops the photo itself
/// before sending — a frame left set is never silently ignored.
/// Marks drawn on the full photo survive the crop: they are
/// re-mapped into the cropped photo's coordinates. A cropped GIF
/// becomes a still PNG, like a marked-up one. Cancel (X / back)
/// sends nothing.
class PhotoEditorScreen extends StatefulWidget {
  const PhotoEditorScreen({
    super.key,
    required this.imagePath,
    this.title = 'Send photo',
    this.squareCropOnly = false,
  });
  final String imagePath;

  /// Square-crop-only mode (v1.9.9, profile photos): the editor
  /// opens straight into crop mode locked to a 1:1 square — no
  /// pen, no caption, no Send. 'Use photo' crops and returns the
  /// cropped file at once (PhotoEditResult.path); X / back
  /// cancels with null.
  final bool squareCropOnly;

  /// App bar title — 'Send photo' when it is the send flow,
  /// 'Edit photo' when the full-screen preview opens it just
  /// to crop / mark (v1.4.44).
  final String title;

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

  // Crop (v1.4.36): the photo being edited — the original path,
  // or the cropped copy after Apply. The crop frame is stored as
  // fractions of the DISPLAYED photo rect (0..1), so it maps
  // straight onto image pixels whatever the screen size.
  // v2.5.9: there is no Apply button any more — the frame stays
  // pending until Send crops it (see _applyCrop / _send). Marks
  // drawn before the crop are re-mapped into the cropped photo,
  // which needs the last LayoutBuilder box size (kept here).
  late String _basePath;
  int? _imgW;
  int? _imgH;
  Size? _lastBoxSize;
  bool _cropMode = false;
  Rect _cropRect = const Rect.fromLTRB(0, 0, 1, 1);
  double? _cropAspect; // null = free
  int _cropHandle = -1; // 0..3 = corners TL/TR/BR/BL, 4 = move, -1 = none
  Offset _cropStart = Offset.zero;
  Rect _cropStartRect = Rect.zero;

  /// True when the crop frame actually cuts something off
  /// (v2.5.9): a full-frame "crop" is a no-op and Send skips it.
  bool get _cropDirty {
    const full = Rect.fromLTRB(0, 0, 1, 1);
    const eps = 0.005;
    return (_cropRect.left - full.left).abs() > eps ||
        (_cropRect.top - full.top).abs() > eps ||
        (_cropRect.right - full.right).abs() > eps ||
        (_cropRect.bottom - full.bottom).abs() > eps;
  }

  @override
  void initState() {
    super.initState();
    _basePath = widget.imagePath;
    // Square-crop-only mode (v1.9.9): straight into crop mode
    // locked to 1:1 — the frame is centred once the dims load.
    if (widget.squareCropOnly) {
      _cropMode = true;
      _cropAspect = 1.0;
    }
    _loadDims();
  }

  Future<void> _loadDims() async {
    try {
      final bytes = await File(_basePath).readAsBytes();
      final decoded = img.decodeImage(bytes);
      if (decoded == null || !mounted) return;
      setState(() {
        _imgW = decoded.width;
        _imgH = decoded.height;
      });
      // Square-crop-only mode: centre the largest true square
      // now the dims are known (see _aspectRect).
      if (widget.squareCropOnly) _setAspect(1.0);
    } catch (_) {
      return;
    }
  }

  /// The rect the photo actually occupies inside a box of [box]
  /// (BoxFit.contain, centred) — the crop frame lives in here.
  Rect _displayedRect(Size box) => _displayedRectFor(box, _imgW, _imgH);

  /// Same, for explicit pixel dims (v2.5.9): the stroke re-map
  /// in _applyCrop needs the displayed rect of the CROPPED photo
  /// (new dims) in the same box as the old one.
  Rect _displayedRectFor(Size box, int? w, int? h) {
    if (w == null || h == null || w == 0 || h == 0) {
      return Rect.fromLTWH(0, 0, box.width, box.height);
    }
    final scale = (box.width / w).clamp(0.0, box.height / h).toDouble();
    final dw = w * scale;
    final dh = h * scale;
    return Rect.fromLTWH((box.width - dw) / 2, (box.height - dh) / 2, dw, dh);
  }

  /// Crop frame in display coordinates, from the stored fractions.
  Rect _cropDisplayRect(Rect disp) => Rect.fromLTRB(
    disp.left + _cropRect.left * disp.width,
    disp.top + _cropRect.top * disp.height,
    disp.left + _cropRect.right * disp.width,
    disp.top + _cropRect.bottom * disp.height,
  );

  /// Centre a rect of [aspect] (width / height in IMAGE pixels)
  /// inside [frame]. The aspect math uses the image dimensions:
  /// fraction width and height are measured against different
  /// display lengths, so `h = w / aspect` in fractions is only
  /// a true ratio when the photo is square — for a portrait or
  /// landscape photo the old formula cropped 1:2 instead of
  /// 1:1. With pixel dims: h = w * imgW / (aspect * imgH).
  Rect _aspectRect(Rect frame, double aspect) {
    final w = _imgW;
    final h = _imgH;
    final k = (w == null || h == null || w == 0 || h == 0) ? 1.0 : w / h;
    final c = frame.center;
    var fw = frame.width;
    var fh = fw * k / aspect;
    if (fh > frame.height) {
      fh = frame.height;
      fw = fh * aspect / k;
    }
    return Rect.fromCenter(center: c, width: fw, height: fh);
  }

  void _setAspect(double? aspect) {
    setState(() {
      _cropAspect = aspect;
      if (aspect == null) return;
      _cropRect = _aspectRect(_cropRect, aspect);
    });
  }

  void _resetCrop() {
    setState(() {
      _cropRect = const Rect.fromLTRB(0, 0, 1, 1);
      // Square-crop-only mode stays locked to 1:1 — reset
      // re-centres the largest square instead of freeing it.
      _cropAspect = widget.squareCropOnly ? 1.0 : null;
      if (widget.squareCropOnly) {
        _cropRect = _aspectRect(_cropRect, 1.0);
      }
    });
  }

  /// Re-map one stroke's points from the full photo's display
  /// rect into the cropped photo's display rect (v2.5.9): a point
  /// is first measured as a fraction of the full photo, then as a
  /// fraction of the crop frame, then placed in the new displayed
  /// rect. Points outside the frame clamp to its edge, so a
  /// stroke crossing the frame stays continuous instead of
  /// vanishing. Returns the points unchanged when the box size
  /// was never laid out (crop then falls back to clearing marks).
  List<Offset> _remapStrokePoints(
    List<Offset> points,
    Rect disp,
    Rect newDisp,
  ) {
    final crop = _cropRect;
    if (disp.width <= 0 ||
        disp.height <= 0 ||
        crop.width <= 0 ||
        crop.height <= 0) {
      return points;
    }
    return points.map((p) {
      final qx = (p.dx - disp.left) / disp.width;
      final qy = (p.dy - disp.top) / disp.height;
      final nx = ((qx - crop.left) / crop.width).clamp(0.0, 1.0).toDouble();
      final ny = ((qy - crop.top) / crop.height).clamp(0.0, 1.0).toDouble();
      return Offset(
        newDisp.left + nx * newDisp.width,
        newDisp.top + ny * newDisp.height,
      );
    }).toList();
  }

  /// Apply the pending crop (v2.5.9 — no button calls this any
  /// more except square-crop-only 'Use photo' and Send): cut the
  /// pixels with package:image, swap the photo for the cropped
  /// copy. Marks drawn on the full photo are RE-MAPPED into the
  /// cropped photo (they used to be cleared, so drawing then
  /// cropping lost the drawing); the redo stack is cleared, its
  /// points belong to the old photo. Returns false when the crop
  /// could not be made — Send aborts instead of sending the
  /// uncropped photo. [silent] skips the snackbar (the Send path).
  Future<bool> _applyCrop({bool silent = false}) async {
    final w = _imgW;
    final h = _imgH;
    if (w == null || h == null) return false;
    if (!_cropDirty && !widget.squareCropOnly) return true;
    final bytes = await () async {
      try {
        return await File(_basePath).readAsBytes();
      } catch (_) {
        return null;
      }
    }();
    if (bytes == null) return false;
    final decoded = img.decodeImage(bytes);
    if (decoded == null) {
      if (mounted && !silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not crop this photo.')),
        );
      }
      return false;
    }
    final x = (_cropRect.left * decoded.width).round().clamp(
      0,
      decoded.width - 1,
    );
    final y = (_cropRect.top * decoded.height).round().clamp(
      0,
      decoded.height - 1,
    );
    final cw = (_cropRect.width * decoded.width).round().clamp(
      1,
      decoded.width - x,
    );
    final ch = (_cropRect.height * decoded.height).round().clamp(
      1,
      decoded.height - y,
    );
    final cropped = img.copyCrop(decoded, x: x, y: y, width: cw, height: ch);
    final dir = await getApplicationDocumentsDirectory();
    final out = File(
      '${dir.path}/media/cropped_${DateTime.now().millisecondsSinceEpoch}.png',
    );
    await out.create(recursive: true);
    await out.writeAsBytes(img.encodePng(cropped));
    // Square-crop-only mode (v1.9.9): the cropped square is
    // the result — return it at once instead of staying in
    // the editor (no pen / caption / Send in this mode).
    if (widget.squareCropOnly) {
      if (mounted) {
        Navigator.pop(context, (path: out.path, caption: ''));
      }
      return true;
    }
    if (!mounted) return false;
    // Re-map the marks into the cropped photo (v2.5.9) when the
    // box was laid out; otherwise the old behaviour — clear them
    // rather than drawing them at wrong coordinates.
    final box = _lastBoxSize;
    final List<DrawStroke> remapped;
    if (box != null) {
      final disp = _displayedRect(box);
      final newDisp = _displayedRectFor(box, cropped.width, cropped.height);
      remapped = _strokes
          .map(
            (s) => DrawStroke(
              _remapStrokePoints(s.points, disp, newDisp),
              s.color,
              s.width,
              s.isEraser,
            ),
          )
          .toList();
    } else {
      remapped = [];
    }
    final current = _current;
    final DrawStroke? remappedCurrent = current == null || box == null
        ? null
        : DrawStroke(
            _remapStrokePoints(
              current.points,
              _displayedRect(box),
              _displayedRectFor(box, cropped.width, cropped.height),
            ),
            current.color,
            current.width,
            current.isEraser,
          );
    setState(() {
      _basePath = out.path;
      _imgW = cropped.width;
      _imgH = cropped.height;
      _cropRect = const Rect.fromLTRB(0, 0, 1, 1);
      _cropAspect = null;
      _cropMode = false;
      _strokes
        ..clear()
        ..addAll(remapped);
      _redo.clear();
      _current = remappedCurrent;
    });
    if (!silent) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cropped — draw on it if you like.')),
      );
    }
    return true;
  }

  // Crop drag (v1.4.36): a corner within 28px resizes that
  // corner, a drag inside the frame moves it, anywhere else
  // does nothing. Aspect lock (if set) is re-applied around
  // the frame centre after each move.
  void _cropPanStart(Offset pos, Rect disp) {
    final r = _cropDisplayRect(disp);
    const hit = 28.0;
    final corners = [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft];
    var handle = -1;
    var best = hit;
    for (var i = 0; i < 4; i++) {
      final d = (corners[i] - pos).distance;
      if (d < best) {
        best = d;
        handle = i;
      }
    }
    if (handle == -1 && r.contains(pos)) handle = 4;
    _cropHandle = handle;
    _cropStart = pos;
    _cropStartRect = _cropRect;
  }

  void _cropPanUpdate(Offset pos, Rect disp) {
    if (_cropHandle == -1) return;
    final dx = (pos.dx - _cropStart.dx) / disp.width;
    final dy = (pos.dy - _cropStart.dy) / disp.height;
    final s = _cropStartRect;
    var r = s;
    switch (_cropHandle) {
      case 0:
        r = Rect.fromLTRB(
          (s.left + dx).clamp(0.0, s.right - 0.05).toDouble(),
          (s.top + dy).clamp(0.0, s.bottom - 0.05).toDouble(),
          s.right,
          s.bottom,
        );
      case 1:
        r = Rect.fromLTRB(
          s.left,
          (s.top + dy).clamp(0.0, s.bottom - 0.05).toDouble(),
          (s.right + dx).clamp(s.left + 0.05, 1.0).toDouble(),
          s.bottom,
        );
      case 2:
        r = Rect.fromLTRB(
          s.left,
          s.top,
          (s.right + dx).clamp(s.left + 0.05, 1.0).toDouble(),
          (s.bottom + dy).clamp(s.top + 0.05, 1.0).toDouble(),
        );
      case 3:
        r = Rect.fromLTRB(
          (s.left + dx).clamp(0.0, s.right - 0.05).toDouble(),
          s.top,
          s.right,
          (s.bottom + dy).clamp(s.top + 0.05, 1.0).toDouble(),
        );
      case 4:
        final w = s.width;
        final h = s.height;
        final left = (s.left + dx).clamp(0.0, 1.0 - w).toDouble();
        final top = (s.top + dy).clamp(0.0, 1.0 - h).toDouble();
        r = Rect.fromLTWH(left, top, w, h);
    }
    final aspect = _cropAspect;
    if (aspect != null && _cropHandle != 4) {
      // True ratio in image pixels (see _aspectRect) — the
      // frame stays square on screen while it is dragged.
      r = _aspectRect(r, aspect).intersect(const Rect.fromLTRB(0, 0, 1, 1));
    }
    setState(() => _cropRect = r);
  }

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

  /// Crop toolbar (v1.4.36, Apply removed v2.5.9): aspect
  /// presets + Reset / Cancel. There is NO Apply button any
  /// more — Done just leaves crop mode and keeps the frame
  /// pending; Send crops it (see _send). Drag a corner to
  /// resize, drag inside to move. Square-crop-only mode
  /// (v1.9.9): the ratio is locked to 1:1, so no aspect chips —
  /// and no Cancel-crop X either (the AppBar X cancels the
  /// whole flow); 'Use photo' crops and returns the square at
  /// once — it is the only action there, so it stays.
  Widget _cropToolbar() {
    const aspects = <String, double?>{
      'Free': null,
      '1:1': 1,
      '4:3': 4 / 3,
      '16:9': 16 / 9,
    };
    final squareOnly = widget.squareCropOnly;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            if (!squareOnly)
              for (final e in aspects.entries)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: ChoiceChip(
                    label: Text(e.key),
                    selected: _cropAspect == e.value,
                    onSelected: (_) => _setAspect(e.value),
                  ),
                ),
            if (!squareOnly) const SizedBox(width: 8),
            // v1.7.0: shared pill — primary. Square-only: 'Use
            // photo' crops + returns. Normal mode: 'Done' only
            // leaves crop mode — the frame stays pending and
            // Send applies it, so a set frame is never lost
            // by leaving crop mode to draw on the photo.
            BuraqPillButton(
              icon: Icons.check_rounded,
              label: squareOnly ? 'Use photo' : 'Done',
              // v2.6.1: apply the crop immediately on Done (not deferred
              // to Send) so the user sees the cropped result at once and
              // knows crop worked. squareCropOnly pops the screen;
              // normal mode crops + reloads the preview in-place.
              onPressed: squareOnly
                  ? () => _applyCrop()
                  : () async {
                      if (_cropDirty) {
                        await _applyCrop(silent: true);
                      }
                      if (mounted) setState(() => _cropMode = false);
                    },
              variant: BuraqPillVariant.primary,
            ),
            const SizedBox(width: 4),
            IconButton(
              icon: const Icon(Icons.refresh_rounded),
              tooltip: 'Reset frame',
              onPressed: _resetCrop,
            ),
            if (!squareOnly)
              IconButton(
                icon: const Icon(Icons.close_rounded),
                tooltip: 'Cancel crop',
                onPressed: () => setState(() {
                  _cropMode = false;
                  _resetCrop();
                }),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _send() async {
    if (_sending) return;
    setState(() => _sending = true);
    try {
      // Auto-apply a pending crop (v2.5.9): a frame left set
      // is cropped here, before anything is sent — Send never
      // sends the uncropped photo. If the crop fails, stop
      // instead of sending the wrong photo.
      if (_cropDirty) {
        final ok = await _applyCrop(silent: true);
        if (!ok) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Could not crop this photo.'),
              ),
            );
          }
          return;
        }
      }
      // No marks: send the original file untouched — the base
      // photo, which after the auto-crop above is the cropped copy.
      if (_strokes.isEmpty && _current == null) {
        if (mounted) {
          Navigator.pop(context, (
            path: _basePath,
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
        title: Text(widget.title),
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
                    // The crop frame lives in the photo's displayed
                    // rect, so the gestures need the box size.
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final box = Size(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        // Kept for the stroke re-map when Send
                        // auto-applies a pending crop (v2.5.9).
                        _lastBoxSize = box;
                        final disp = _displayedRect(box);
                        return GestureDetector(
                          // Smooth + fast: only rebuild when the finger
                          // actually moved — raw touch events fire many
                          // near-duplicate points. In crop mode the
                          // same drags move/resize the crop frame.
                          onPanStart: _cropMode
                              ? (d) => _cropPanStart(d.localPosition, disp)
                              : _marking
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
                          onPanUpdate: _cropMode
                              ? (d) => _cropPanUpdate(d.localPosition, disp)
                              : _marking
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
                          onPanEnd: _cropMode
                              ? (_) => _cropHandle = -1
                              : _marking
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
                          // The crop overlay sits OUTSIDE the
                          // RepaintBoundary — it must never be baked
                          // into the sent photo.
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              RepaintBoundary(
                                key: _shotKey,
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    Image.file(
                                      File(_basePath),
                                      fit: BoxFit.contain,
                                      errorBuilder: (_, __, ___) =>
                                          const Center(
                                            child: Text(
                                              'Could not load this photo.',
                                            ),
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
                              if (_cropMode)
                                Positioned.fill(
                                  child: CustomPaint(
                                    painter: _CropOverlayPainter(
                                      _cropDisplayRect(disp),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Crop toolbar (v1.4.36): aspect presets + Apply / Reset,
          // shown instead of the mark toolbar while cropping.
          if (_cropMode) _cropToolbar(),
          // Mark toolbar: pen / eraser toggle, colours, undo, redo,
          // clear. The pen is on by default — tap the pen again to
          // turn marking off and just look at the photo.
          // Hidden in square-crop-only mode (v1.9.9): there is
          // nothing to mark — the crop toolbar is the whole UI.
          if (!_cropMode && !widget.squareCropOnly)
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
                    IconButton(
                      icon: Icon(
                        Icons.crop_rounded,
                        // v2.5.9: a pending frame (set, not yet
                        // sent) shows in primary colour, so the
                        // user can see a crop is waiting to be
                        // applied on Send.
                        color: _cropDirty ? scheme.primary : null,
                      ),
                      tooltip: _cropDirty
                          ? 'Crop — frame set, applies on Send'
                          : 'Crop',
                      onPressed: _imgW == null
                          ? null
                          : () => setState(() {
                              _cropMode = true;
                              _marking = false;
                              // Keep a frame the user already set
                              // (v2.5.9) — only start from full
                              // frame when nothing is pending.
                              if (!_cropDirty) _resetCrop();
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
          // Hidden in square-crop-only mode (v1.9.9): the crop
          // toolbar's 'Use photo' is the only action.
          if (!widget.squareCropOnly)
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

/// Crop overlay (v1.4.36): dims everything outside the frame,
/// draws the frame border + corner handles. Painted outside the
/// RepaintBoundary, so it never ends up in the sent photo.
class _CropOverlayPainter extends CustomPainter {
  _CropOverlayPainter(this.frame);
  final Rect frame;

  @override
  void paint(Canvas canvas, Size size) {
    final dim = Paint()..color = Colors.black.withOpacity(0.6);
    final hole = Path()
      ..addRect(Rect.fromLTWH(0, 0, size.width, size.height))
      ..addRect(frame)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(hole, dim);
    canvas.drawRect(
      frame,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    // Rule-of-thirds guides inside the frame.
    final guide = Paint()
      ..color = Colors.white.withOpacity(0.5)
      ..strokeWidth = 1;
    for (var i = 1; i < 3; i++) {
      final x = frame.left + frame.width * i / 3;
      canvas.drawLine(Offset(x, frame.top), Offset(x, frame.bottom), guide);
      final y = frame.top + frame.height * i / 3;
      canvas.drawLine(Offset(frame.left, y), Offset(frame.right, y), guide);
    }
    final handle = Paint()..color = Colors.white;
    for (final c in [
      frame.topLeft,
      frame.topRight,
      frame.bottomRight,
      frame.bottomLeft,
    ]) {
      canvas.drawCircle(c, 7, handle);
      canvas.drawCircle(
        c,
        7,
        Paint()
          ..color = Colors.black54
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(_CropOverlayPainter old) => old.frame != frame;
}
