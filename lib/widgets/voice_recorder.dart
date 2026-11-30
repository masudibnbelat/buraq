import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../services/voice_service.dart';

/// Real voice recording in the composer, WhatsApp-style (the layout
/// from the user's video): one tap on the mic starts. While
/// recording the composer shows a red trash (discard) on the left,
/// a red dot + timer + REAL-TIME WAVEFORM in the middle (bars driven
/// by the microphone amplitude from [VoiceService], `record`
/// package `onAmplitudeChanged` — bars grow with loudness, shrink
/// when quiet, nothing random), a pause / resume button, and a
/// green send circle on the right. Pause freezes the timer and the
/// waveform; resume continues the same take.
///
/// The in-inbox voice option (the "Voice message" row in the
/// attachments sheet in chat_screen.dart) is REMOVED — this composer
/// mic is the only voice entry point. See the Phase 2 patch text in
/// the coordinator report for that chat_screen.dart change.
class VoiceRecorderBar extends StatefulWidget {
  const VoiceRecorderBar({super.key, required this.onSendVoice});
  final void Function(String filePath, int seconds) onSendVoice;

  @override
  State<VoiceRecorderBar> createState() => _VoiceRecorderBarState();
}

class _VoiceRecorderBarState extends State<VoiceRecorderBar> {
  final VoiceService _voice = VoiceService();

  /// Rolling window of recent levels (one per amplitude tick) that
  /// the waveform draws from — newest on the right.
  final List<double> _levels = <double>[];
  static const _maxBars = 32;

  @override
  void initState() {
    super.initState();
    _voice.level.addListener(_onLevel);
  }

  void _onLevel() {
    if (!mounted) return;
    setState(() {
      _levels.add(_voice.level.value);
      if (_levels.length > _maxBars) {
        _levels.removeRange(0, _levels.length - _maxBars);
      }
    });
  }

  @override
  void dispose() {
    _voice.level.removeListener(_onLevel);
    _voice.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_voice.recording.value) {
      await _stop(send: true);
      return;
    }
    _levels.clear();
    final ok = await _voice.start();
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_voice.error ?? 'Could not start recording.')),
      );
      return;
    }
    if (mounted) setState(() {});
  }

  Future<void> _togglePause() async {
    if (_voice.paused.value) {
      await _voice.resume();
    } else {
      await _voice.pause();
    }
    if (mounted) setState(() {});
  }

  Future<void> _stop({required bool send}) async {
    if (send) {
      final result = await _voice.stop();
      if (!mounted) return;
      setState(() => _levels.clear());
      if (result != null) widget.onSendVoice(result.path, result.seconds);
    } else {
      await _voice.cancel();
      if (mounted) setState(() => _levels.clear());
    }
  }

  String _label(int secs) =>
      '${(secs ~/ 60).toString().padLeft(2, '0')}:${(secs % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<bool>(
      valueListenable: _voice.recording,
      builder: (context, recording, _) {
        if (!recording) {
          // Single tap starts recording — no hold, no repeated taps.
          return IconButton(
            icon: const Icon(Icons.mic_rounded),
            tooltip: 'Record voice message',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
            onPressed: _toggle,
          );
        }
        // Recording, WhatsApp-style: red trash (discard) · red dot
        // + timer + live waveform · pause / resume · green send.
        // The whole row replaces the mic inside the composer pill.
        return Expanded(
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.delete_rounded, color: Colors.red),
                tooltip: 'Discard recording',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                onPressed: () => _stop(send: false),
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ValueListenableBuilder<int>(
                      valueListenable: _voice.seconds,
                      builder: (context, secs, _) =>
                          ValueListenableBuilder<bool>(
                            valueListenable: _voice.paused,
                            builder: (context, paused, _) => Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: const BoxDecoration(
                                    color: Colors.red,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  paused
                                      ? 'Paused · ${_label(secs)}'
                                      : _label(secs),
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: paused
                                        ? scheme.onSurfaceVariant
                                        : Colors.red,
                                  ),
                                ),
                              ],
                            ),
                          ),
                    ),
                    const SizedBox(height: 2),
                    RealWaveform(levels: List.of(_levels)),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              ValueListenableBuilder<bool>(
                valueListenable: _voice.paused,
                builder: (context, paused, _) => IconButton(
                  icon: Icon(
                    paused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                  ),
                  tooltip: paused ? 'Resume recording' : 'Pause recording',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  onPressed: _togglePause,
                ),
              ),
              // Green send circle, like WhatsApp's.
              Container(
                width: 40,
                height: 40,
                decoration: const BoxDecoration(
                  color: Color(0xFF25D366),
                  shape: BoxShape.circle,
                ),
                child: IconButton(
                  icon: const Icon(
                    Icons.send_rounded,
                    color: Colors.white,
                    size: 20,
                  ),
                  tooltip: 'Send voice message',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  onPressed: () => _stop(send: true),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Waveform drawn from REAL mic levels: each bar's height is its
/// level (0.0 silent … 1.0 loud), newest bar on the right. A bar
/// never drops below its 4 px floor so silence still shows a faint
/// trace instead of vanishing. Bars decay visually because the
/// level itself falls when the room goes quiet.
class RealWaveform extends StatelessWidget {
  const RealWaveform({super.key, required this.levels});
  final List<double> levels;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const maxH = 28.0;
    return SizedBox(
      height: maxH,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: List.generate(max(1, levels.length), (i) {
          final level = i < levels.length ? levels[i] : 0.0;
          final h = 4.0 + level * (maxH - 4.0);
          return Container(
            margin: const EdgeInsets.symmetric(horizontal: 1),
            width: 3,
            height: h,
            decoration: BoxDecoration(
              color: scheme.primary,
              borderRadius: BorderRadius.circular(2),
            ),
          );
        }),
      ),
    );
  }
}

/// Voice bubble: plays the REAL recorded file back, with play/pause
/// and a progress bar. Falls back to a plain label when the file is
/// gone (e.g. deleted from storage).
class VoiceBubble extends StatefulWidget {
  const VoiceBubble({
    super.key,
    required this.durationSec,
    required this.isMine,
    this.filePath,
  });
  final int durationSec;
  final bool isMine;
  final String? filePath;

  @override
  State<VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<VoiceBubble> {
  final AudioPlayer _player = AudioPlayer();
  bool _playing = false;
  Duration _position = Duration.zero;
  Duration _total = Duration.zero;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<void>? _doneSub;

  @override
  void initState() {
    super.initState();
    _total = Duration(seconds: widget.durationSec);
    _posSub = _player.onPositionChanged.listen((p) {
      if (mounted) setState(() => _position = p);
    });
    _doneSub = _player.onPlayerComplete.listen((_) {
      if (mounted) {
        setState(() {
          _playing = false;
          _position = Duration.zero;
        });
      }
    });
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _doneSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    final path = widget.filePath;
    if (path == null || !await File(path).exists()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Voice file is no longer on this phone.'),
          ),
        );
      }
      return;
    }
    if (_playing) {
      await _player.pause();
      if (mounted) setState(() => _playing = false);
    } else {
      await _player.play(DeviceFileSource(path));
      if (mounted) setState(() => _playing = true);
    }
  }

  String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final progress =
        (_position.inMilliseconds /
                (_total.inMilliseconds > 0 ? _total.inMilliseconds : 1))
            .clamp(0.0, 1.0);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
          onPressed: _toggle,
        ),
        Flexible(
          child: SizedBox(
            width: 120,
            child: LinearProgressIndicator(value: progress),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          _playing
              ? _fmt(_position)
              : '0:${widget.durationSec.toString().padLeft(2, '0')}',
          style: const TextStyle(fontSize: 12),
        ),
      ],
    );
  }
}
