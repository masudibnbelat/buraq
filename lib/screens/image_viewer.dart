import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:gal/gal.dart';
import 'package:video_player/video_player.dart';

import '../models/models.dart';

/// Full-screen media viewer: tap an image or video bubble to open
/// it full screen.
/// Image: pinch to zoom, drag to pan.
/// Video: plays full screen — tap the video or the bottom button to
/// pause / resume, with a progress bar and time.
/// Top-right 3-dot menu on both: Save (copies the file into the
/// phone gallery) and Forward (sends this message to another chat).
class MediaViewerScreen extends StatefulWidget {
  const MediaViewerScreen({
    super.key,
    required this.message,
    required this.onForward,
  });
  final ChatMessage message;

  /// Forward this message — the chat screen owns the picker + send.
  final VoidCallback onForward;

  @override
  State<MediaViewerScreen> createState() => _MediaViewerScreenState();
}

class _MediaViewerScreenState extends State<MediaViewerScreen> {
  VideoPlayerController? _controller;
  bool _showPauseIcon = false;
  int _lastSecond = -1;
  bool _lastPlaying = false;
  double _speed = 1.0;

  bool get _isVideo => widget.message.kind == MessageKind.video;

  @override
  void initState() {
    super.initState();
    if (_isVideo) {
      final path = widget.message.filePath;
      if (path != null) {
        final c = VideoPlayerController.file(File(path));
        _controller = c;
        // Rebuild only when the second or the playing state changes,
        // so the progress bar + pause button stay live without a
        // rebuild on every frame.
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
          setState(() {});
          c.play();
        });
      }
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  void _togglePlayPause() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
      } else {
        c.play();
      }
      _showPauseIcon = true;
    });
    Future.delayed(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _showPauseIcon = false);
    });
  }

  Future<void> _save() async {
    final path = widget.message.filePath;
    if (path == null) return;
    try {
      if (_isVideo) {
        await Gal.putVideo(path);
      } else {
        await Gal.putImage(path);
      }
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Saved to gallery.')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not save: $e')));
      }
    }
  }

  void _forward() {
    Navigator.pop(context);
    widget.onForward();
  }

  String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  void _cycleSpeed() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() {
      _speed = _speed == 1.0
          ? 1.5
          : _speed == 1.5
          ? 2.0
          : 1.0;
      c.setPlaybackSpeed(_speed);
    });
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.message;
    final title = m.kind == MessageKind.drawing ? 'Drawing' : m.fileName ?? '';
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: title.isEmpty ? null : Text(title),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert_rounded),
            tooltip: 'More',
            onSelected: (v) {
              if (v == 'save') _save();
              if (v == 'forward') _forward();
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'save',
                child: Row(
                  children: [
                    Icon(Icons.download_rounded, size: 20),
                    SizedBox(width: 12),
                    Text('Save'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'forward',
                child: Row(
                  children: [
                    // v1.4.30: same custom forward arrow as the chat
                    // bubbles (assets/forward_arrow.svg, currentColor).
                    // v1.4.42: height 16, matching the bubble icon.
                    SvgPicture.asset(
                      'assets/forward_arrow.svg',
                      height: 16,
                      colorFilter: ColorFilter.mode(
                        Theme.of(context).colorScheme.onSurface,
                        BlendMode.srcIn,
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Text('Forward'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: _isVideo ? _videoBody(m) : _imageBody(m),
    );
  }

  Widget _imageBody(ChatMessage m) {
    final path = m.filePath;
    if (path == null) {
      return const Center(
        child: Text(
          'Image file is gone.',
          style: TextStyle(color: Colors.white),
        ),
      );
    }
    return Stack(
      children: [
        Center(
          child: InteractiveViewer(
            child: Image.file(
              File(path),
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Text(
                'Image file is gone.',
                style: TextStyle(color: Colors.white),
              ),
            ),
          ),
        ),
        // Size chip in one corner (v1.4.2), same as video.
        if (m.fileSizeBytes > 0)
          Positioned(
            top: 12,
            right: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _formatSize(m.fileSizeBytes),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          ),
      ],
    );
  }

  Widget _videoBody(ChatMessage m) {
    final c = _controller;
    if (c == null) {
      return const Center(
        child: Text(
          'Video file is gone.',
          style: TextStyle(color: Colors.white),
        ),
      );
    }
    if (!c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }
    final duration = c.value.duration;
    final position = c.value.position;
    // Size + duration chip in one corner of the video (v1.4.2).
    final chipLabel = [
      if (m.fileSizeBytes > 0) _formatSize(m.fileSizeBytes),
      _fmt(duration),
    ].join(' • ');
    return Column(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: _togglePlayPause,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Center(
                  child: AspectRatio(
                    aspectRatio: c.value.aspectRatio,
                    child: VideoPlayer(c),
                  ),
                ),
                if (_showPauseIcon)
                  Icon(
                    c.value.isPlaying
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    color: Colors.white70,
                    size: 72,
                  ),
                Positioned(
                  top: 12,
                  right: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      chipLabel,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        // Playback controls: pause/resume + progress bar + speed.
        Container(
          padding: const EdgeInsets.fromLTRB(8, 0, 16, 20),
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
                tooltip: c.value.isPlaying ? 'Pause' : 'Play',
                onPressed: _togglePlayPause,
              ),
              Text(
                _fmt(position),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
              Expanded(
                child: Slider(
                  value: position.inMilliseconds.toDouble().clamp(
                    0,
                    duration.inMilliseconds.toDouble(),
                  ),
                  max: duration.inMilliseconds.toDouble() > 0
                      ? duration.inMilliseconds.toDouble()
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
                _fmt(duration),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
              TextButton(
                onPressed: _cycleSpeed,
                child: Text(
                  '${_speed}x',
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
