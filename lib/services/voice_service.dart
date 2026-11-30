import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

/// Voice recording logic, kept out of the widget so the composer can
/// own it without duplicating recorder code.
///
/// Tap-to-record (NOT hold-to-record): one tap starts, a second tap
/// (or the send button) stops and sends, the trash button discards.
/// The live level comes from the REAL microphone amplitude
/// (`AudioRecorder.onAmplitudeChanged`, `record` ^7.2.0 — already in
/// pubspec.yaml, no new dependency): `Amplitude.current` is dBFS
/// (about -160 silent … 0 loud), normalised to 0.0 … 1.0. Quiet
/// speech hovers low, loud speech pushes the bars up; silence lets
/// them fall. Nothing here is random.
class VoiceService {
  VoiceService() : _recorder = AudioRecorder();

  final AudioRecorder _recorder;

  /// 0.0 (silent) … 1.0 (loud), updated ~10x/second while recording.
  final ValueNotifier<double> level = ValueNotifier<double>(0);

  /// Whole seconds recorded so far.
  final ValueNotifier<int> seconds = ValueNotifier<int>(0);

  /// True from [start] until [stop]/[cancel] finishes.
  final ValueNotifier<bool> recording = ValueNotifier<bool>(false);

  StreamSubscription<Amplitude>? _ampSub;
  Timer? _timer;
  String? _path;
  bool _disposed = false;

  /// dBFS floor: at or below this the mic is treated as silent.
  /// -60 dBFS keeps room noise near zero while normal speech
  /// (typically -30 … -10 dBFS) still moves the bars clearly.
  static double normaliseLevel(double dbfs) {
    if (dbfs.isNaN || dbfs.isInfinite) return 0;
    return ((dbfs + 60) / 60).clamp(0.0, 1.0);
  }

  Future<bool> get hasPermission async {
    try {
      return await _recorder.hasPermission();
    } catch (_) {
      return false;
    }
  }

  /// Start recording. Returns false (with [error] set) when the mic
  /// is unavailable or permission was denied — the widget shows it.
  String? error;

  Future<bool> start() async {
    error = null;
    if (recording.value) return true;
    try {
      if (!await hasPermission) {
        error =
            'Microphone permission denied — allow it in app settings to send voice messages.';
        return false;
      }
      final dir = await getApplicationDocumentsDirectory();
      final voiceDir = Directory('${dir.path}/voice');
      await voiceDir.create(recursive: true);
      _path =
          '${voiceDir.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
      await _recorder.start(
        const RecordConfig(encoder: AudioEncoder.aacLc),
        path: _path!,
      );
      if (_disposed) return false;
      recording.value = true;
      seconds.value = 0;
      level.value = 0;
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!_disposed) seconds.value++;
      });
      // Real mic amplitude, 100 ms cadence. The stream only emits
      // while recording; it is cancelled in [stop]/[cancel].
      _ampSub = _recorder
          .onAmplitudeChanged(const Duration(milliseconds: 100))
          .listen(
            (a) {
              if (!_disposed) level.value = normaliseLevel(a.current);
            },
            onError: (_) {
              if (!_disposed) level.value = 0;
            },
          );
      return true;
    } catch (e) {
      error = 'Could not start recording: $e';
      await _cleanupRecorder();
      return false;
    }
  }

  /// Stop and return the recorded file + seconds, or null when
  /// nothing usable was recorded (under 1 second). Callers send
  /// only when the result is non-null.
  Future<({String path, int seconds})?> stop() async {
    final path = _path;
    final secs = seconds.value;
    await _cleanupRecorder();
    if (_disposed) return null;
    recording.value = false;
    level.value = 0;
    seconds.value = 0;
    if (path == null || secs <= 0) return null;
    final file = File(path);
    if (!await file.exists()) return null;
    return (path: path, seconds: secs);
  }

  /// Stop and throw the recording away.
  Future<void> cancel() async {
    final path = _path;
    await _cleanupRecorder();
    if (!_disposed) {
      recording.value = false;
      level.value = 0;
      seconds.value = 0;
    }
    if (path != null) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  Future<void> _cleanupRecorder() async {
    _timer?.cancel();
    _timer = null;
    await _ampSub?.cancel();
    _ampSub = null;
    try {
      await _recorder.stop();
    } catch (_) {}
    _path = null;
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _ampSub?.cancel();
    level.dispose();
    seconds.dispose();
    recording.dispose();
    _recorder.dispose();
  }
}
