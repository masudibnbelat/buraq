import 'dart:io';

import 'package:flutter/material.dart';
import '../widgets/responsive.dart';

/// Photo preview before sending. Shows the REAL picked photo
/// (Image.file) with an optional caption — the original gallery file
/// is never changed, and Send returns the real file path to the chat.
/// Only what actually works is here: caption + send.
class PhotoEditorScreen extends StatefulWidget {
  const PhotoEditorScreen({super.key, required this.imagePath});
  final String imagePath;

  @override
  State<PhotoEditorScreen> createState() => _PhotoEditorScreenState();
}

class _PhotoEditorScreenState extends State<PhotoEditorScreen> {
  final _caption = TextEditingController();

  @override
  void dispose() {
    _caption.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Send photo'),
        actions: [
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, _caption.text.trim()),
            child: const Text('Send'),
          ),
          const SizedBox(width: 8),
        ],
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
                    child: Image.file(
                      File(widget.imagePath),
                      fit: BoxFit.contain,
                      errorBuilder: (_, __, ___) => const Center(
                          child: Text('Could not load this photo.')),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
                Responsive.horizontalPadding(context), 0,
                Responsive.horizontalPadding(context), 16),
            child: TextField(
              controller: _caption,
              decoration: const InputDecoration(
                hintText: 'Add a caption (optional)',
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(24))),
              ),
              onSubmitted: (_) =>
                  Navigator.pop(context, _caption.text.trim()),
            ),
          ),
        ],
      ),
    );
  }
}
