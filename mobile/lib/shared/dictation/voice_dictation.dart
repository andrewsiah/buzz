/// Talking instead of typing: records 16 kHz mono PCM (as Snack web records)
/// and turns it into text with Snack Cloud's speech to text, a piece at a
/// time while the person talks (see rolling_transcription.dart), so there is
/// no length limit short of [voiceDictationMaxDuration]. Used by the chat
/// composer's mic and the Catch-up reply box.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:record/record.dart';

import '../snack/snack_account.dart';
import 'rolling_transcription.dart';

export 'rolling_transcription.dart'
    show RollingTranscriptionCancelled, RollingTranscriptionFailed;

/// Longest spoken message: a safety net for a forgotten mic, far beyond a
/// long ramble. Pieces are sent while recording, so length costs no wait.
const voiceDictationMaxDuration = Duration(minutes: 30);

/// Speech to text for a recorded WAV piece, through Snack Cloud.
typedef VoiceTranscriber =
    Future<String> Function(String channelId, Uint8List wav);

/// The microphone: 16 kHz mono 16-bit little-endian PCM as it is recorded.
abstract interface class VoiceDictation {
  /// Input level, 0..1, while recording.
  Stream<double> get levels;

  /// Recorded PCM chunks; closes after [stop] delivers the last one.
  Stream<Uint8List> get audio;

  /// Throws [VoiceDictationMicDenied] without microphone access.
  Future<void> start();

  /// Stops recording; the rest of the audio still arrives on [audio].
  Future<void> stop();

  /// Stops and throws the recording away.
  Future<void> cancel();

  Future<void> dispose();
}

class VoiceDictationMicDenied implements Exception {
  const VoiceDictationMicDenied();
}

/// The words for a failed dictation: the recording is kept for Retry.
String voiceDictationFailedMessage(Object error, {required String signedOut}) {
  final cause = error is RollingTranscriptionFailed ? error.cause : error;
  return cause is SnackSignedOut
      ? signedOut
      : "Couldn't reach Snack. Your recording is kept — tap Retry.";
}

/// Keeps the screen on while the mic is open: iPhone auto-lock (as short as
/// 30 s) would send the app to the background, which throws the recording
/// away. A no-op where the platform has no handler (tests, Android).
class KeepAwake {
  const KeepAwake([this._channel = const MethodChannel('buzz/keep_awake')]);
  final MethodChannel _channel;

  Future<void> set(bool on) async {
    try {
      await _channel.invokeMethod<void>('set', on);
    } on MissingPluginException {
      // Nothing to keep awake here.
    } on PlatformException {
      // Best effort: recording still works, the screen may just lock.
    }
  }
}

final keepAwakeProvider = Provider<KeepAwake>((ref) => const KeepAwake());

/// One spoken message: the mic plus the rolling transcription behind it.
class DictationSession {
  DictationSession({
    required this.dictation,
    required PieceTranscriber transcribe,
    KeepAwake keepAwake = const KeepAwake(),
    RollingTranscription? rolling,
  }) : _keepAwake = keepAwake,
       _rolling =
           rolling ??
           RollingTranscription(
             transcribe: transcribe,
             isPermanent: (error) => error is SnackSignedOut,
           );

  final VoiceDictation dictation;
  final KeepAwake _keepAwake;
  final RollingTranscription _rolling;
  StreamSubscription<Uint8List>? _audio;
  final _audioDone = Completer<void>();
  bool _awake = false;
  bool _ended = false;
  bool _stopping = false;
  Future<void>? _opening;

  Stream<double> get levels => dictation.levels;

  /// Pieces turned into text, of pieces so far.
  ValueListenable<TranscriptionProgress> get progress => _rolling.progress;

  /// Opens the mic. Throws [VoiceDictationMicDenied] without access.
  Future<void> start() async {
    _audio = dictation.audio.listen(
      _rolling.add,
      onDone: () {
        if (!_audioDone.isCompleted) _audioDone.complete();
      },
    );
    final opening = dictation.start();
    _opening = opening;
    await opening;
    // Stopped (or thrown away) while the mic was still opening: don't keep
    // the screen awake for a take that already ended.
    if (_ended || _stopping) return;
    _awake = true;
    unawaited(_keepAwake.set(true));
  }

  /// Stops the mic and resolves with everything said, in order. Throws
  /// [RollingTranscriptionFailed] (the audio is kept: call [retry]) or
  /// [RollingTranscriptionCancelled].
  Future<String> stop() async {
    _stopping = true;
    _sleep();
    // A Send tapped while the mic is still opening must stop it after it
    // opens, or the recorder would start afterwards and never stop.
    try {
      await _opening;
    } catch (_) {}
    await dictation.stop();
    // The last chunk can trail the stop; don't hang if the stream never closes.
    await _audioDone.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    return _rolling.finish();
  }

  /// After a failed [stop]: sends the pieces that failed again.
  Future<String> retry() => _rolling.retry();

  /// Ends everything; nothing heard is used.
  Future<void> dispose() async {
    _ended = true;
    _sleep();
    _rolling.cancel();
    final audio = _audio?.cancel();
    await dictation.dispose();
    await audio;
  }

  void _sleep() {
    if (!_awake) return;
    _awake = false;
    unawaited(_keepAwake.set(false));
  }
}

/// Text the e2e test "says" into the mic on the simulator, which has no
/// microphone and no speech to text on its test stack. Empty in real builds.
const _e2eDictation = String.fromEnvironment('SNACK_E2E_DICTATION');

final voiceDictationFactoryProvider = Provider<VoiceDictation Function()>(
  (ref) => _e2eDictation.isNotEmpty
      ? _ScriptedVoiceDictation.new
      : DeviceVoiceDictation.new,
);

final voiceTranscriberProvider = Provider<VoiceTranscriber>((ref) {
  if (_e2eDictation.isNotEmpty) return (_, _) async => _e2eDictation;
  final account = ref.read(snackAccountProvider);
  return account.transcribe;
});

/// Streams PCM from the `record` plugin.
class DeviceVoiceDictation implements VoiceDictation {
  DeviceVoiceDictation({AudioRecorder? recorder})
    : _recorder = recorder ?? AudioRecorder();

  final AudioRecorder _recorder;
  final _levels = StreamController<double>.broadcast();
  final _audio = StreamController<Uint8List>();
  StreamSubscription<Uint8List>? _stream;
  bool _disposed = false;

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Stream<Uint8List> get audio => _audio.stream;

  @override
  Future<void> start() async {
    if (!await _recorder.hasPermission()) throw const VoiceDictationMicDenied();
    if (_disposed) throw StateError('Recording was cancelled.');
    final stream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: dictationSampleRate,
        numChannels: 1,
        autoGain: true,
        echoCancel: true,
        noiseSuppress: true,
      ),
    );
    if (_disposed) {
      await _recorder.cancel();
      throw StateError('Recording was cancelled.');
    }
    _stream = stream.listen(
      (chunk) {
        if (_audio.isClosed) return;
        _audio.add(chunk);
        if (!_levels.isClosed) _levels.add(pcmLevel(chunk));
      },
      onDone: _close,
      onError: (Object _) => _close(),
    );
  }

  void _close() {
    if (!_audio.isClosed) unawaited(_audio.close());
  }

  @override
  Future<void> stop() async {
    await _recorder.stop();
    // The plugin closes the stream after the last chunk; if it doesn't, the
    // session's wait gives up on its own.
  }

  @override
  Future<void> cancel() async {
    await _recorder.cancel();
    await _stream?.cancel();
    _close();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    try {
      await _recorder.cancel();
    } catch (_) {}
    await _stream?.cancel();
    _close();
    await _recorder.dispose();
    await _levels.close();
  }
}

/// The e2e stand-in for the mic: plays levels and half a second of tone.
class _ScriptedVoiceDictation implements VoiceDictation {
  final _levels = StreamController<double>.broadcast();
  final _audio = StreamController<Uint8List>();
  Timer? _timer;

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Stream<Uint8List> get audio => _audio.stream;

  @override
  Future<void> start() async {
    var tick = 0;
    _timer = Timer.periodic(const Duration(milliseconds: 80), (_) {
      if (_levels.isClosed) return;
      _levels.add(0.2 + 0.6 * (math.sin(tick++) + 1) / 2);
    });
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    if (_audio.isClosed) return;
    _audio.add(tonePcm(const Duration(milliseconds: 500)));
    await _audio.close();
  }

  @override
  Future<void> cancel() async => _timer?.cancel();

  @override
  Future<void> dispose() async {
    _timer?.cancel();
    if (!_audio.isClosed) await _audio.close();
    await _levels.close();
  }
}

/// 16 kHz mono 16-bit PCM of a 440 Hz tone: "speech" for tests and the
/// simulator (silence is skipped, never sent).
Uint8List tonePcm(Duration length, {double amplitude = 0.3}) {
  final samples = dictationSampleRate * length.inMilliseconds ~/ 1000;
  final data = ByteData(samples * 2);
  for (var i = 0; i < samples; i++) {
    final v = amplitude * math.sin(2 * math.pi * 440 * i / dictationSampleRate);
    data.setInt16(i * 2, (v * 32767).round(), Endian.little);
  }
  return data.buffer.asUint8List();
}

class DictationLevelsPainter extends CustomPainter {
  DictationLevelsPainter(this.levels, this.color);
  final List<double> levels;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const bar = 3.0;
    const gap = 3.0;
    final count = (size.width / (bar + gap)).floor();
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = bar;
    final shown = levels.length > count
        ? levels.sublist(levels.length - count)
        : levels;
    final mid = size.height / 2;
    for (var i = 0; i < count; i++) {
      final at = i - (count - shown.length);
      final level = at >= 0 ? shown[at] : 0.04;
      final half = math.max(1.5, level * size.height / 2);
      final x = i * (bar + gap) + bar / 2;
      canvas.drawLine(Offset(x, mid - half), Offset(x, mid + half), paint);
    }
  }

  @override
  bool shouldRepaint(DictationLevelsPainter old) =>
      old.levels != levels || old.color != color;
}
