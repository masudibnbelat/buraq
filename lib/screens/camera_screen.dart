// Location: lib/screens/camera_screen.dart
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Buraq's OWN camera (v1.1.35) — the composer's camera button opens
/// this live preview inside Buraq (never the phone's camera app).
/// The captured photo pops back as a file path and goes into the
/// chat as an image message through the same copy → caption → send
/// flow as a picked photo (so it is stored locally and shows
/// offline).
///
/// v1.4.2: full-screen preview (the old centred AspectRatio left
/// black bars), portrait only, and a working front/back switch —
/// the old switch silently failed on some phones because the new
/// controller was initialised while the old one still held the
/// camera; the old controller is now disposed FIRST.
class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> {
  List<CameraDescription> _cameras = [];
  CameraController? _controller;
  CameraLensDirection _direction = CameraLensDirection.back;
  bool _initializing = true;
  bool _capturing = false;
  bool _switching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Portrait only while the camera is open.
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _startCamera(_direction);
  }

  Future<void> _startCamera(CameraLensDirection direction) async {
    setState(() {
      _initializing = true;
      _error = null;
    });
    try {
      // Dispose the old controller FIRST: initialising a new one
      // while the old still holds the camera fails on some phones
      // (the old switch bug — tap did nothing).
      final old = _controller;
      _controller = null;
      await old?.dispose();
      if (_cameras.isEmpty) {
        _cameras = await availableCameras();
      }
      if (_cameras.isEmpty) {
        if (mounted) {
          setState(() {
            _initializing = false;
            _error = 'No camera found on this phone.';
          });
        }
        return;
      }
      final desc = _cameras.firstWhere(
        (c) => c.lensDirection == direction,
        orElse: () => _cameras.first,
      );
      final controller = CameraController(
        desc,
        ResolutionPreset.high,
        enableAudio: false,
      );
      await controller.initialize();
      _controller = controller;
      _direction = desc.lensDirection;
      if (mounted) setState(() => _initializing = false);
    } catch (e) {
      if (mounted) {
        setState(() {
          _initializing = false;
          _error = 'Could not open the camera. Check camera permission.';
        });
      }
    }
  }

  Future<void> _capture() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized || _capturing) {
      return;
    }
    setState(() => _capturing = true);
    try {
      final file = await controller.takePicture();
      if (mounted) Navigator.pop(context, file.path);
    } catch (_) {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<void> _switchCamera() async {
    if (_cameras.length < 2 || _switching || _capturing) return;
    setState(() => _switching = true);
    try {
      await _startCamera(
        _direction == CameraLensDirection.back
            ? CameraLensDirection.front
            : CameraLensDirection.back,
      );
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  void dispose() {
    // Portrait lock ends with the camera screen.
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final hasTwoCameras = _cameras.length >= 2;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Full-screen preview: the preview is scaled to COVER the
          // whole screen (cropped edges, no black bars) instead of
          // the old centred AspectRatio box.
          if (controller != null &&
              controller.value.isInitialized &&
              !_initializing)
            _FullScreenPreview(controller: controller)
          else if (_error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            )
          else
            const Center(child: CircularProgressIndicator(color: Colors.white)),
          // Top bar: close.
          SafeArea(
            child: Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: IconButton(
                  icon: const Icon(Icons.close_rounded, color: Colors.white),
                  onPressed: () => Navigator.pop(context),
                ),
              ),
            ),
          ),
          // Bottom controls: front/back switch + capture.
          SafeArea(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 32),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      onPressed: hasTwoCameras && !_switching
                          ? _switchCamera
                          : null,
                      icon: _switching
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                color: Colors.white,
                                strokeWidth: 2,
                              ),
                            )
                          : const Icon(
                              Icons.cameraswitch_rounded,
                              color: Colors.white,
                              size: 32,
                            ),
                    ),
                    const SizedBox(width: 40),
                    GestureDetector(
                      onTap: _capture,
                      child: Container(
                        width: 72,
                        height: 72,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 4),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Container(
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                            ),
                            child: _capturing
                                ? const Padding(
                                    padding: EdgeInsets.all(16),
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : null,
                          ),
                        ),
                      ),
                    ),
                    // Right spacer = switch button width (48) + the
                    // same 40 gap, so the capture button stays centred.
                    const SizedBox(width: 88),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The camera preview scaled to cover the whole screen (the
/// camera plugin's own full-screen recipe): the scale factor
/// comes from the screen aspect vs the preview aspect, so the
/// preview fills every pixel and the edges crop instead of
/// letterboxing.
class _FullScreenPreview extends StatelessWidget {
  const _FullScreenPreview({required this.controller});
  final CameraController controller;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    var scale = size.aspectRatio * controller.value.aspectRatio;
    if (scale < 1) scale = 1 / scale;
    return Transform.scale(
      scale: scale,
      child: Center(child: CameraPreview(controller)),
    );
  }
}
