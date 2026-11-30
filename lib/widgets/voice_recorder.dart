import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../services/voice_service.dart';
import 'common.dart';

/// Real voice recording in the composer, WhatsApp-style (the layout
/// from the user's screenshots): one tap on the mic starts, and
/// while recording the WHOLE composer becomes the recording panel —
/// the chat screen hides the Message field, the camera button and
/// the + button (see `onRecordingChanged`), so the panel gets the
/// full width and can never overflow. Two rows, exactly like
/// WhatsApp:
///   top:    red dot + timer · LIVE WAVEFORM · "1" view-once circle
///   bottom: red trash circle · big Pause / Resume pill · green send
/// The waveform is REAL-TIME (bars driven by the microphone
/// amplitude from [VoiceService], `record` package
/// `onAmplitudeChanged` — bars grow with loudness, shrink when
/// quiet, nothing random). Pause freezes the timer and the waveform;
/// resume continues the same take. The "1" circle is WhatsApp's
/// view-once toggle: tap it and the ring fills white — the voice
/// message can then be played exactly once by the receiver.
///
/// The in-inbox voice option (the "Voice message" row in the
/// attachments sheet in chat_screen.dart) is REMOVED — this composer
/// mic is the only voice entry point. See the Phase 2 patch text in
/// the coordinator report for that chat_screen.dart change.
class VoiceRecorderBar extends StatefulWidget {
  const VoiceRecorderBar({
    super.key,
    required this.onSendVoice,
    this.onRecordingChanged,
  });
  /// path, seconds, viewOnce, waveform levels (0..1, sampled while
  /// recording — the bubble draws these as the WhatsApp waveform).
  final void Function(String filePath, int seconds, bool viewOnce, List<double> waveform)
  onSendVoice;

  /// Fires when recording starts / stops, so the chat screen can
  /// hide the Message field, camera and + button while recording.
  final void Function(bool recording)? onRecordingChanged;

  @override
  State<VoiceRecorderBar> createState() => _VoiceRecorderBarState();
}

class _VoiceRecorderBarState extends State<VoiceRecorderBar> {
  final VoiceService _voice = VoiceService();

  /// Rolling window of recent levels (one per amplitude tick) that
  /// the waveform draws from — newest on the right.
  final List<double> _levels = <double>[];
  static const _maxBars = 32;

  /// View-once (the "1" circle): on = the receiver plays it once.
  bool _viewOnce = false;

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
    widget.onRecordingChanged?.call(true);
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
    final viewOnce = _viewOnce;
    // Capture the waveform BEFORE the setState below clears it.
    final levels = List<double>.of(_levels);
    if (send) {
      final result = await _voice.stop();
      if (!mounted) return;
      setState(() {
        _levels.clear();
        _viewOnce = false;
      });
      widget.onRecordingChanged?.call(false);
      if (result != null) {
        widget.onSendVoice(result.path, result.seconds, viewOnce, levels);
      }
    } else {
      await _voice.cancel();
      if (mounted) {
        setState(() {
          _levels.clear();
          _viewOnce = false;
        });
      }
      widget.onRecordingChanged?.call(false);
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
        // Recording, WhatsApp-style, two rows filling the whole
        // composer (the chat screen hides the Message field, the
        // camera and the + button while recording, so this can
        // never overflow):
        //   top:    red dot + timer · live waveform · "1" view-once
        //   bottom: red trash · big Pause / Resume pill · green send
        return Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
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
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    color: paused
                                        ? scheme.onSurfaceVariant
                                        : Theme.of(context)
                                              .colorScheme
                                              .onSurface,
                                  ),
                                ),
                              ],
                            ),
                          ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(child: RealWaveform(levels: List.of(_levels))),
                    const SizedBox(width: 12),
                    // "1" view-once circle (WhatsApp): tap to turn
                    // on — the ring fills white and the voice can
                    // be played exactly once by the receiver.
                    GestureDetector(
                      onTap: () => setState(() => _viewOnce = !_viewOnce),
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _viewOnce ? Colors.white : null,
                          border: _viewOnce
                              ? null
                              : Border.all(
                                  color: scheme.onSurfaceVariant,
                                  width: 1.5,
                                ),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          '1',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            color: _viewOnce
                                ? Colors.black
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    // Red trash circle.
                    Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.15),
                        shape: BoxShape.circle,
                      ),
                      child: IconButton(
                        icon: const Icon(
                          Icons.delete_rounded,
                          color: Colors.red,
                        ),
                        tooltip: 'Discard recording',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        onPressed: () => _stop(send: false),
                      ),
                    ),
                    const SizedBox(width: 12),
                    // Big Pause / Resume pill.
                    Expanded(
                      child: SizedBox(
                        height: 56,
                        child: ValueListenableBuilder<bool>(
                          valueListenable: _voice.paused,
                          builder: (context, paused, _) => FilledButton.icon(
                            onPressed: _togglePause,
                            style: FilledButton.styleFrom(
                              backgroundColor:
                                  scheme.surfaceContainerHighest,
                              foregroundColor: scheme.onSurface,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(28),
                              ),
                            ),
                            icon: Icon(
                              paused
                                  ? Icons.play_arrow_rounded
                                  : Icons.pause_rounded,
                              size: 26,
                            ),
                            label: Text(
                              paused ? 'Resume' : 'Pause',
                              style: const TextStyle(fontSize: 17),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    // Green send circle.
                    Container(
                      width: 56,
                      height: 56,
                      decoration: const BoxDecoration(
                        color: Color(0xFF25D366),
                        shape: BoxShape.circle,
                      ),
                      child: IconButton(
                        icon: const Icon(
                          Icons.send_rounded,
                          color: Colors.white,
                          size: 26,
                        ),
                        tooltip: 'Send voice message',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 56,
                          minHeight: 56,
                        ),
                        onPressed: () => _stop(send: true),
                      ),
                    ),
                  ],
                ),
              ],
            ),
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
        mainAxisAlignment: MainAxisAlignment.start,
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

/// Voice bubble, WhatsApp-style (the user's screenshot): sender
/// avatar with a mic badge on the left, play / pause, the REAL
/// waveform from [waveform] (mic levels sampled while recording —
/// played bars in full colour, the rest faded, a dot at the
/// playhead), and the duration under the waveform. Falls back to a
/// plain progress line when there is no waveform (voices recorded
/// before waveforms existed). Falls back to a plain label when the
/// file is gone (e.g. deleted from storage).
///
/// View-once: when [viewOnce] is true the bubble plays exactly
/// once — when playback finishes, [onViewOnceOpened] fires and the
/// chat screen deletes the file and replaces the bubble with
/// "Opened". While [viewOnceOpened] is true the bubble shows that
/// label and has no player at all.
class VoiceBubble extends StatefulWidget {
  const VoiceBubble({
    super.key,
    required this.durationSec,
    required this.isMine,
    this.filePath,
    this.viewOnce = false,
    this.viewOnceOpened = false,
    this.onViewOnceOpened,
    this.waveform = const [],
    required this.avatarName,
    required this.avatarColor,
    this.avatarUrl,
  });
  final int durationSec;
  final bool isMine;
  final String? filePath;
  final bool viewOnce;
  final bool viewOnceOpened;
  final VoidCallback? onViewOnceOpened;
  final List<double> waveform;

  /// Sender avatar shown on the left (mine = me, otherwise the
  /// other person). Falls back to the initial letter when there is
  /// no photo — same as the chat list.
  final String avatarName;
  final Color avatarColor;
  final String? avatarUrl;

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
      // One full play of a view-once voice uses it up.
      if (widget.viewOnce && !widget.viewOnceOpened) {
        widget.onViewOnceOpened?.call();
      }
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
    // Already played once: no player, just the "Opened" label.
    if (widget.viewOnce && widget.viewOnceOpened) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.visibility_off_rounded,
            size: 20,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Text(
            'Opened',
            style: TextStyle(
              fontSize: 13,
              fontStyle: FontStyle.italic,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    }
    final progress =
        (_position.inMilliseconds /
                (_total.inMilliseconds > 0 ? _total.inMilliseconds : 1))
            .clamp(0.0, 1.0);
    final scheme = Theme.of(context).colorScheme;
    final fg = widget.isMine ? scheme.onPrimary : scheme.onSurface;
    return Row(
      mainAxisSize: MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // Sender avatar with the mic badge (WhatsApp shows the same).
        Stack(
          clipBehavior: Clip.none,
          children: [
            UserAvatar(
              name: widget.avatarName,
              color: widget.avatarColor,
              radius: 20,
              imageUrl: widget.avatarUrl,
            ),
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: scheme.surfaceContainerHighest,
                    width: 1,
                  ),
                ),
                child: Icon(
                  Icons.mic_rounded,
                  size: 10,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(width: 4),
        IconButton(
          icon: Icon(
            _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
            color: fg,
            size: 28,
          ),
          onPressed: _toggle,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.waveform.isNotEmpty)
                _BubbleWaveform(
                  levels: widget.waveform,
                  progress: progress,
                  color: fg,
                )
              else
                LinearProgressIndicator(
                  value: progress,
                  color: fg,
                  backgroundColor: fg.withValues(alpha: 0.3),
                ),
              const SizedBox(height: 4),
              Text(
                _playing
                    ? _fmt(_position)
                    : '0:${widget.durationSec.toString().padLeft(2, '0')}',
                style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.8)),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The waveform inside a voice bubble: bars resampled to the width
/// available, played bars in full [color], the rest faded, with a
/// dot at the playhead — WhatsApp's look.
class _BubbleWaveform extends StatelessWidget {
  const _BubbleWaveform({
    required this.levels,
    required this.progress,
    required this.color,
  });
  final List<double> levels;
  final double progress;
  final Color color;

  @override
  Widget build(BuildContext context) {
    const maxH = 28.0;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 160.0;
        final count = (width / 5).floor().clamp(8, 48);
        final barW = width / count;
        final played = (progress * count).floor();
        return SizedBox(
          width: width,
          height: maxH,
          child: Stack(
            children: [
              Row(
                children: List.generate(count, (i) {
                  final src = levels.isEmpty
                      ? 0
                      : (i * levels.length / count).floor().clamp(
                          0,
                          levels.length - 1,
                        );
                  final level = levels.isEmpty
                      ? 0.0
                      : levels[src].clamp(0.0, 1.0);
                  final h = 4.0 + level * (maxH - 4.0);
                  return Container(
                    margin: EdgeInsets.only(right: i < count - 1 ? 2 : 0),
                    width: 3,
                    height: h,
                    decoration: BoxDecoration(
                      color: i < played
                          ? color
                          : color.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  );
                }),
              ),
              // Playhead dot at the boundary between played / unplayed.
              Positioned(
                left: (played * barW - 4).clamp(0.0, width - 8),
                top: (maxH - 8) / 2,
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
