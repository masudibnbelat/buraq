import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../services/voice_service.dart';
import '../theme/app_theme.dart';
import 'pill_button.dart';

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
  final void Function(
    String filePath,
    int seconds,
    bool viewOnce,
    List<double> waveform,
  )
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
                                        : Theme.of(
                                            context,
                                          ).colorScheme.onSurface,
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
                    // Big Pause / Resume pill (v1.7.0: the shared
                    // pill component — neutral, large; was a one-off
                    // FilledButton at height 56). The icon and label
                    // still flip with the paused state, as before.
                    Expanded(
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _voice.paused,
                        builder: (context, paused, _) => BuraqPillButton(
                          icon: paused
                              ? Icons.play_arrow_rounded
                              : Icons.pause_rounded,
                          label: paused ? 'Resume' : 'Pause',
                          onPressed: _togglePause,
                          variant: BuraqPillVariant.neutral,
                          large: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    // Green send circle.
                    Container(
                      width: 56,
                      height: 56,
                      decoration: const BoxDecoration(
                        color: AppColors.onlineGreen,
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
    // Fires once when the file is probed for its length (v1.4.41):
    // the chat screen persists the probed seconds on the message,
    // so the bubble shows the real duration from then on.
    this.onDurationProbed,
    this.waveform = const [],
    this.sizeBytes = 0,
    // Still downloading (v2.5.9): the full bubble renders — play
    // button spot shows a spinner instead of play, waveform and
    // size/duration already there. The chat screen swaps this for
    // the real player the moment the file lands.
    this.downloading = false,
    // Footer (v2.5.9): the lock + time + ticks the chat screen
    // owns, rendered at the END of the size/duration row — one
    // meta row, not two (size row above, footer row below).
    this.footer,
  });
  final int durationSec;
  final bool isMine;
  final String? filePath;
  final bool viewOnce;
  final bool viewOnceOpened;
  final VoidCallback? onViewOnceOpened;
  final void Function(int seconds)? onDurationProbed;
  final List<double> waveform;

  /// File size in bytes (v1.4.2) — shown next to the duration.
  final int sizeBytes;
  final bool downloading;
  final Widget? footer;

  @override
  State<VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<VoiceBubble> {
  final AudioPlayer _player = AudioPlayer();
  bool _playing = false;
  // True once the playback source is loaded on [_player] (v1.5.8):
  // pausing then pressing play again must RESUME from where it
  // stopped, not restart from 0 — the old code called play() again,
  // which restarts the file, so the position never seemed to move.
  bool _sourceSet = false;
  Duration _position = Duration.zero;
  Duration _total = Duration.zero;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<void>? _doneSub;

  /// True once the file-probe below has run (v1.4.41) — it runs
  /// at most once per bubble, never on every rebuild.
  bool _probed = false;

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
          _sourceSet = false;
        });
      }
    });
    // No duration was ever sent with this voice (v1.4.41): read it
    // off the audio file itself, so an old received voice stops
    // showing 0:00. The file is on this phone already (auto-
    // download) or the probe silently does nothing.
    if (widget.durationSec <= 0) _probeDuration();
  }

  @override
  void didUpdateWidget(covariant VoiceBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.durationSec > 0 && widget.durationSec != oldWidget.durationSec) {
      _total = Duration(seconds: widget.durationSec);
    }
  }

  /// Read the real length off the local audio file with a
  /// throwaway player (never the playback player, so probing can
  /// never disturb a play in progress). Reports the seconds to
  /// the chat screen once, so the message is healed in the DB.
  Future<void> _probeDuration() async {
    if (_probed) return;
    _probed = true;
    final path = widget.filePath;
    if (path == null) return;
    final probe = AudioPlayer();
    try {
      if (!await File(path).exists()) return;
      await probe.setSource(DeviceFileSource(path));
      final d = await probe.getDuration();
      if (d == null || d.inSeconds <= 0) return;
      if (!mounted) return;
      setState(() => _total = d);
      widget.onDurationProbed?.call(d.inSeconds);
    } catch (_) {
      // Unreadable file — the bubble keeps showing 0:00 rather
      // than crashing the chat.
    } finally {
      await probe.dispose();
    }
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _doneSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    // Still downloading (v2.5.9): no file yet — the spinner
    // sits where play will be, and tapping it does nothing.
    if (widget.downloading) return;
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
    } else if (_sourceSet) {
      // Paused mid-voice: RESUME from the stopped position (v1.5.8).
      // Calling play() again would restart the file from 0.
      await _player.resume();
      if (mounted) setState(() => _playing = true);
    } else {
      await _player.play(DeviceFileSource(path));
      _sourceSet = true;
      if (mounted) setState(() => _playing = true);
    }
  }

  /// Jump to a point in the voice (v1.5.8): tap / drag on the
  /// waveform. Works while playing and while paused — a paused
  /// seek stays paused at the new position until play is pressed.
  Future<void> _seekTo(double fraction) async {
    final path = widget.filePath;
    if (path == null || !await File(path).exists()) return;
    if (_total.inMilliseconds <= 0) return;
    final target = Duration(
      milliseconds: (_total.inMilliseconds * fraction.clamp(0.0, 1.0)).round(),
    );
    try {
      if (!_sourceSet) {
        await _player.setSource(DeviceFileSource(path));
        _sourceSet = true;
      }
      await _player.seek(target);
      if (mounted) setState(() => _position = target);
    } catch (_) {
      // Seek unsupported for this file — the voice just keeps
      // playing from where it is.
    }
  }

  /// Seek helpers for the waveform tap/drag (v1.5.8): convert a tap
  /// x-position (local to the waveform box) or a drag global
  /// position into a 0..1 fraction of the voice.
  void _seekFromLocal(double dx, BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || box.size.width <= 0) return;
    _seekTo(dx / box.size.width);
  }

  void _seekFromGlobal(Offset global, BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || box.size.width <= 0) return;
    _seekTo(box.globalToLocal(global).dx / box.size.width);
  }

  String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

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
    // Played vs unplayed must be unmistakable (v1.5.8): the old
    // code coloured played bars full [fg] and the rest fg at 0.35
    // alpha — on a light bubble that reads as "all black bars".
    // Played bars are now a strong colour (app blue for received
    // voices, white on my blue bubble); unplayed bars are faint.
    final playedColor = widget.isMine ? scheme.onPrimary : scheme.primary;
    final unplayedColor = fg.withValues(alpha: widget.isMine ? 0.30 : 0.25);
    // WhatsApp-style clock (v1.5.8): while playing — and while
    // paused mid-voice — show "elapsed / total" so it is always
    // clear how far into the voice it is; at rest show size •
    // total as before.
    final showPosition = _playing || _position > Duration.zero;
    // Downloading (v2.5.9): no waveform was ever sent with this
    // voice — show a faint placeholder wave so the bubble still
    // looks like a voice bubble while the file downloads.
    final levels = widget.waveform.isNotEmpty
        ? widget.waveform
        : widget.downloading
        ? const <double>[
            0.5, 0.8, 0.4, 0.9, 0.6, 0.7, 0.5, 0.85,
            0.45, 0.75, 0.6, 0.9, 0.5, 0.7, 0.55, 0.8,
            0.4, 0.65, 0.75, 0.5, 0.85, 0.6, 0.7, 0.45,
          ]
        : const <double>[];
    return Row(
      mainAxisSize: MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // No avatar in a voice bubble: a voice message needs no
        // profile picture — the play button comes first, then the
        // waveform, which expands (Expanded below) into the freed
        // space. v2.5.9: the -8px shift into the bubble padding
        // is gone — the bubble padding itself is tighter now, so
        // the button sits at the edge without the shift, and the
        // dead space the user circled on the left is gone.
        // Downloading: a spinner in the play button's exact spot.
        widget.downloading
            ? SizedBox(
                width: 36,
                height: 36,
                child: Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: fg,
                    ),
                  ),
                ),
              )
            : IconButton(
                icon: Icon(
                  _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  color: fg,
                  size: 28,
                ),
                onPressed: _toggle,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              ),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Tap / drag on the waveform to seek (v1.5.8). The
              // Builder gives the seek helpers the waveform box
              // itself — the state's own context would be the
              // whole bubble row, and the fraction would be wrong.
              // Downloading: no seek — there is no file yet.
              Builder(
                builder: (waveContext) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: widget.downloading
                      ? null
                      : (d) =>
                          _seekFromLocal(d.localPosition.dx, waveContext),
                  onHorizontalDragUpdate: widget.downloading
                      ? null
                      : (d) =>
                          _seekFromGlobal(d.globalPosition, waveContext),
                  child: SizedBox(
                    height: 28,
                    child: levels.isNotEmpty
                        ? _BubbleWaveform(
                            levels: levels,
                            progress: progress,
                            playedColor: playedColor,
                            unplayedColor: unplayedColor,
                          )
                        : LinearProgressIndicator(
                            value: progress,
                            color: playedColor,
                            backgroundColor: unplayedColor,
                          ),
                  ),
                ),
              ),
              const SizedBox(height: 2),
              // ONE meta row (v2.5.9): size • duration on the
              // left, the chat screen's footer (lock + time +
              // ticks) on the right — the old layout had the size
              // on one row and the footer on a second row below
              // it, which is the two-row stack the user circled.
              Row(
                children: [
                  Text(
                    showPosition
                        ? '${_fmt(_position)} / ${_fmt(_total)}'
                        : widget.sizeBytes > 0
                        ? '${_formatSize(widget.sizeBytes)} • ${_fmt(_total)}'
                        : _fmt(_total),
                    style: TextStyle(
                      fontSize: 12,
                      color: fg.withValues(alpha: 0.8),
                    ),
                  ),
                  if (widget.footer != null) ...[
                    const Spacer(),
                    widget.footer!,
                  ],
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The waveform inside a voice bubble (v1.5.8): played bars in a
/// strong [playedColor] (app blue for received voices, white on my
/// blue bubble), unplayed bars faint in [unplayedColor], with a
/// 10px dot at the playhead — so it is always clear how far into
/// the voice playback is.
class _BubbleWaveform extends StatelessWidget {
  const _BubbleWaveform({
    required this.levels,
    required this.progress,
    required this.playedColor,
    required this.unplayedColor,
  });
  final List<double> levels;
  final double progress;
  final Color playedColor;
  final Color unplayedColor;

  @override
  Widget build(BuildContext context) {
    const maxH = 28.0;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 160.0;
        final count = (width / 5).floor().clamp(8, 48);
        final played = (progress * count).floor();
        // v2.0.5: bar width is derived from the real width, so the
        // bars fill the row exactly — no empty strip at the right.
        // (3px bar + 2px gap) * count used to stop ~20px short on
        // a full-width bubble.
        final barWidth = ((width - (count - 1) * 2) / count).clamp(2.0, 4.0);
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
                    width: barWidth,
                    height: h,
                    decoration: BoxDecoration(
                      color: i < played ? playedColor : unplayedColor,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  );
                }),
              ),
              // Playhead dot at the boundary between played /
              // unplayed, positioned by the exact progress fraction.
              Positioned(
                left: (progress * width - 5).clamp(0.0, width - 10),
                top: (maxH - 10) / 2,
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: playedColor,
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
