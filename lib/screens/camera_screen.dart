// Location: lib/screens/camera_screen.dart
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

/// Buraq's OWN camera (v1.1.35) — the Camera tile and the composer
/// camera button used to open the PHONE's camera app via
/// image_picker (ImageSource.camera). This screen is a live camera
/// preview inside Buraq: capture button, front/back switch, close.
/// The captured photo pops back as a file path and goes into the
/// chat as an image message through the same copy → caption →
/// send flow as a picked photo (so it is stored locally and shows
/// offline). No system camera app is launched anywhere now.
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
  String? _error;

  @override
  void initState() {
    super.initState();
    _startCamera(_direction);
  }

  Future<void> _startCamera(CameraLensDirection direction) async {
    setState(() {
      _initializing = true;
      _error = null;
    });
    try {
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
      final old = _controller;
      _controller = controller;
      _direction = desc.lensDirection;
      await old?.dispose();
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
    if (controller == null ||
        !controller.value.isInitialized ||
        _capturing) {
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

  void _switchCamera() {
    if (_cameras.length < 2) return;
    _startCamera(
      _direction == CameraLensDirection.back
          ? CameraLensDirection.front
          : CameraLensDirection.back,
    );
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (controller != null &&
                controller.value.isInitialized &&
                !_initializing)
              Center(
                child: AspectRatio(
                  aspectRatio: controller.value.aspectRatio,
                  child: CameraPreview(controller),
                ),
              )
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
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            // Top bar: close.
            Positioned(
              top: 8,
              left: 8,
              child: IconButton(
                icon: const Icon(Icons.close_rounded, color: Colors.white),
                onPressed: () => Navigator.pop(context),
              ),
            ),
            // Bottom controls: front/back switch + capture.
            Positioned(
              left: 0,
              right: 0,
              bottom: 32,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    onPressed: _cameras.length < 2 ? null : _switchCamera,
                    icon: const Icon(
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
          ],
        ),
      ),
    );
  }
}
