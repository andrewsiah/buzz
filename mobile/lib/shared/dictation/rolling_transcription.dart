/// Long dictation without a length limit: the recording is cut into ~8-15 s
/// pieces at quiet moments while the person keeps talking, and each piece is
/// turned into text in the background. Stopping only waits for the last
/// piece, so a ten-minute ramble lands as fast as a ten-second one.
///
/// Pure Dart (no plugins), so every case is unit-tested.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// 16 kHz mono 16-bit PCM, as Snack web records.
const dictationSampleRate = 16000;

/// Speech to text for one WAV piece.
typedef PieceTranscriber = Future<String> Function(Uint8List wav);

/// An error retrying can't fix (e.g. signed out): stop at once.
typedef PermanentError = bool Function(Object error);

/// The text of every piece but some couldn't be turned into text, even after
/// retries. The audio is kept: [RollingTranscription.retry] tries again.
class RollingTranscriptionFailed implements Exception {
  const RollingTranscriptionFailed(this.cause);
  final Object cause;
  @override
  String toString() => 'RollingTranscriptionFailed($cause)';
}

/// The transcription was cancelled; nothing it heard should be used.
class RollingTranscriptionCancelled implements Exception {
  const RollingTranscriptionCancelled();
}

/// Progress of the pieces with speech in them.
typedef TranscriptionProgress = ({int done, int total});

enum _PieceState { waiting, sending, backingOff, done, failed }

class _Piece {
  _Piece(this.index, this.wav);
  final int index;
  Uint8List? wav;
  String text = '';
  int attempts = 0;
  _PieceState state = _PieceState.waiting;
  Object? error;
}

class RollingTranscription {
  RollingTranscription({
    required this.transcribe,
    this.isPermanent = _never,
    this.concurrency = 2,
    // Snack Cloud gives Whisper 60 s; leave room for the upload.
    this.requestTimeout = const Duration(seconds: 75),
    this.stopBudget = const Duration(seconds: 90),
    this.backoff = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
    ],
    this.cutAfter = const Duration(seconds: 15),
    this.cutFrom = const Duration(seconds: 8),
    this.silenceRms = 0.005,
  });

  final PieceTranscriber transcribe;
  final PermanentError isPermanent;
  final int concurrency;
  final Duration requestTimeout;

  /// The longest [finish] (or [retry]) waits: then whatever is left is
  /// marked failed (audio kept) so the person sees Retry, never a spinner
  /// that doesn't end.
  final Duration stopBudget;

  /// Waits between attempts; a piece gets `backoff.length + 1` attempts per
  /// round. Stopping (and Retry) starts a fresh round for failed pieces.
  final List<Duration> backoff;

  /// Once this much is buffered, a piece is cut at the quietest 100 ms
  /// between [cutFrom] and [cutAfter].
  final Duration cutAfter;
  final Duration cutFrom;

  /// A piece whose loudest 100 ms is quieter than this is silence: skipped,
  /// so Whisper never invents words ("Thank you.") for it.
  final double silenceRms;

  static bool _never(Object _) => false;

  final _pieces = <_Piece>[];
  final _buffer = BytesBuilder(copy: false);
  int? _oddByte;
  bool _finished = false;
  bool _cancelled = false;
  Object? _permanent;
  int _active = 0;
  // Bumped when a stop's budget runs out: replies and backoffs from before
  // no longer count (a late reply for a still-failed piece is kept, though).
  int _round = 0;
  Completer<void>? _settled;

  /// How many pieces with speech are done, of how many so far.
  final progress = ValueNotifier<TranscriptionProgress>((done: 0, total: 0));

  /// Seconds of audio taken in so far.
  double get seconds => _samplesIn / dictationSampleRate;
  int _samplesIn = 0;

  /// Feeds recorded PCM (16 kHz mono 16-bit little-endian). Cuts a piece
  /// whenever enough is buffered.
  void add(Uint8List pcm) {
    if (_finished || _cancelled || pcm.isEmpty) return;
    var bytes = pcm;
    if (_oddByte != null) {
      bytes = Uint8List(pcm.length + 1)
        ..[0] = _oddByte!
        ..setRange(1, pcm.length + 1, pcm);
      _oddByte = null;
    }
    if (bytes.length.isOdd) {
      _oddByte = bytes.last;
      bytes = Uint8List.sublistView(bytes, 0, bytes.length - 1);
    }
    _buffer.add(bytes);
    _samplesIn += bytes.length ~/ 2;
    final limit = _samples(cutAfter) * 2;
    while (_buffer.length >= limit) {
      final all = _buffer.takeBytes();
      final cut = _quietestCut(all) * 2;
      _enqueue(Uint8List.sublistView(all, 0, cut));
      _buffer.add(Uint8List.sublistView(all, cut));
    }
  }

  /// No more audio: cuts the rest, retries failed pieces, and resolves with
  /// every piece's text in order. Throws [RollingTranscriptionFailed] (audio
  /// kept; call [retry]) or [RollingTranscriptionCancelled].
  Future<String> finish() {
    if (!_finished) {
      _finished = true;
      final rest = _buffer.takeBytes();
      if (rest.isNotEmpty) _enqueue(rest);
    }
    return _result();
  }

  /// After a failed [finish]: tries the failed pieces again (finished text is
  /// kept) and resolves like [finish].
  Future<String> retry() {
    _permanent = null;
    return finish();
  }

  /// Throws everything away; nothing in flight is used.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final piece in _pieces) {
      piece.wav = null;
    }
    _settled?.complete();
    _settled = null;
  }

  /// Every piece's WAV not yet turned into text (kept for Retry).
  @visibleForTesting
  int get keptPieces => _pieces.where((p) => p.wav != null).length;

  Future<String> _result() async {
    if (_cancelled) throw const RollingTranscriptionCancelled();
    if (_permanent != null) throw RollingTranscriptionFailed(_permanent!);
    // A fresh round for pieces that ran out of attempts.
    for (final piece in _pieces) {
      if (piece.state == _PieceState.failed) {
        piece
          ..state = _PieceState.waiting
          ..attempts = 0;
      }
    }
    _pump();
    final budget = Timer(stopBudget, _giveUp);
    try {
      while (_permanent == null && !_allSettled) {
        final settled = _settled ??= Completer<void>();
        await settled.future;
        if (_cancelled) throw const RollingTranscriptionCancelled();
      }
    } finally {
      budget.cancel();
    }
    if (_cancelled) throw const RollingTranscriptionCancelled();
    if (_permanent != null) throw RollingTranscriptionFailed(_permanent!);
    final failed = _pieces.where((p) => p.state == _PieceState.failed);
    if (failed.isNotEmpty) {
      throw RollingTranscriptionFailed(failed.first.error ?? 'failed');
    }
    final pieces = [..._pieces]..sort((a, b) => a.index.compareTo(b.index));
    return pieces
        .map((p) => p.text.trim())
        .where((t) => t.isNotEmpty)
        .join(' ')
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  /// The stop's budget ran out: every piece not done yet is failed, its
  /// audio kept for Retry; requests still out no longer hold a slot.
  void _giveUp() {
    if (_cancelled) return;
    _round++;
    _active = 0;
    for (final piece in _pieces) {
      if (piece.state != _PieceState.done) {
        piece
          ..state = _PieceState.failed
          ..error ??= TimeoutException('Snack took too long', stopBudget);
      }
    }
    _report();
    _settle();
  }

  bool get _allSettled => _pieces.every(
    (p) => p.state == _PieceState.done || p.state == _PieceState.failed,
  );

  void _enqueue(Uint8List pcm) {
    if (_loudestRms(pcm) < silenceRms) return;
    _pieces.add(_Piece(_pieces.length, wavFromPcm(pcm)));
    _report();
    _pump();
  }

  void _pump() {
    if (_cancelled) return;
    if (_permanent != null) {
      _settle();
      return;
    }
    for (final piece in _pieces) {
      if (_active >= concurrency) break;
      if (piece.state != _PieceState.waiting) continue;
      unawaited(_send(piece));
    }
    _maybeSettle();
  }

  Future<void> _send(_Piece piece) async {
    final round = _round;
    piece.state = _PieceState.sending;
    piece.attempts++;
    _active++;
    Object? failure;
    String text = '';
    final wav = piece.wav;
    try {
      if (wav == null) throw StateError('piece already done');
      text = await transcribe(wav).timeout(requestTimeout);
    } catch (error) {
      failure = error;
    }
    if (_cancelled) return;
    if (round != _round) {
      // Given up on meanwhile; still keep a late success.
      if (failure == null && piece.state != _PieceState.done) {
        piece
          ..text = text
          ..wav = null
          ..state = _PieceState.done;
        _report();
        _pump();
      }
      return;
    }
    _active--;
    if (piece.state == _PieceState.done) {
      // An older round's request already landed this piece (it was given
      // up on, then retried); this answer, good or bad, changes nothing.
      _report();
      _pump();
      return;
    }
    if (failure == null) {
      piece
        ..text = text
        ..wav = null
        ..state = _PieceState.done;
    } else {
      piece.error = failure;
      if (isPermanent(failure)) {
        _permanent = failure;
        piece.state = _PieceState.failed;
      } else if (piece.attempts <= backoff.length) {
        // Waits without holding a slot, then goes back in the queue.
        piece.state = _PieceState.backingOff;
        _report();
        _pump();
        await Future<void>.delayed(backoff[piece.attempts - 1]);
        if (_cancelled || round != _round) return;
        if (piece.state != _PieceState.backingOff) return;
        piece.state = _PieceState.waiting;
      } else {
        piece.state = _PieceState.failed;
      }
    }
    _report();
    _pump();
  }

  void _maybeSettle() {
    if (_permanent != null || (_active == 0 && _allSettled)) _settle();
  }

  void _settle() {
    final settled = _settled;
    _settled = null;
    settled?.complete();
  }

  void _report() {
    progress.value = (
      done: _pieces.where((p) => p.state == _PieceState.done).length,
      total: _pieces.length,
    );
  }

  int _samples(Duration d) => d.inMilliseconds * dictationSampleRate ~/ 1000;

  /// Sample index of the middle of the quietest 100 ms block in
  /// [cutFrom, cutAfter].
  int _quietestCut(Uint8List pcm) {
    final data = ByteData.sublistView(pcm);
    const block = dictationSampleRate ~/ 10;
    final from = _samples(cutFrom);
    final to = math.min(_samples(cutAfter), pcm.length ~/ 2) - block;
    var best = to + block ~/ 2;
    var quietest = double.infinity;
    for (var start = from; start <= to; start += block) {
      final rms = _rms(data, start, block);
      if (rms < quietest) {
        quietest = rms;
        best = start + block ~/ 2;
      }
    }
    return best;
  }

  double _loudestRms(Uint8List pcm) {
    final data = ByteData.sublistView(pcm);
    final samples = pcm.length ~/ 2;
    const block = dictationSampleRate ~/ 10;
    var loudest = 0.0;
    for (var start = 0; start < samples; start += block) {
      loudest = math.max(
        loudest,
        _rms(data, start, math.min(block, samples - start)),
      );
    }
    return loudest;
  }
}

double _rms(ByteData data, int start, int count) {
  if (count <= 0) return 0;
  var sum = 0.0;
  for (var i = start; i < start + count; i++) {
    final v = data.getInt16(i * 2, Endian.little) / 32768;
    sum += v * v;
  }
  return math.sqrt(sum / count);
}

/// Loudness 0..1 of a PCM chunk, for the level bars.
double pcmLevel(Uint8List pcm) {
  final samples = pcm.length ~/ 2;
  if (samples == 0) return 0.04;
  final rms = _rms(ByteData.sublistView(pcm, 0, samples * 2), 0, samples);
  return (rms * 4).clamp(0.04, 1.0).toDouble();
}

/// A 16 kHz mono 16-bit WAV around [pcm].
Uint8List wavFromPcm(Uint8List pcm) {
  final out = Uint8List(44 + pcm.length);
  final data = ByteData.sublistView(out);
  void ascii(int at, String text) {
    for (var i = 0; i < text.length; i++) {
      data.setUint8(at + i, text.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, dictationSampleRate, Endian.little);
  data.setUint32(28, dictationSampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, pcm.length, Endian.little);
  out.setRange(44, out.length, pcm);
  return out;
}
