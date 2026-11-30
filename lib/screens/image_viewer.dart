import 'dart:io';

import 'package:flutter/material.dart';

/// Full-screen image viewer (tap an image bubble to open it).
/// Pinch to zoom, drag to pan.
class ImageViewerScreen extends StatelessWidget {
  const ImageViewerScreen({super.key, required this.filePath, this.title});
  final String filePath;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: title == null ? null : Text(title!),
      ),
      body: Center(
        child: InteractiveViewer(
          child: Image.file(
            File(filePath),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const Text(
                'Image file is gone.',
                style: TextStyle(color: Colors.white)),
          ),
        ),
      ),
    );
  }
}
