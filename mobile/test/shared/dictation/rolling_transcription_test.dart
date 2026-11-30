// Long dictation: pieces are cut at quiet moments and turned into text while
// the person talks; the text comes back complete and in order through slow
// networks, a dropped network, a long outage (kept for Retry) and cancel.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:buzz/shared/dictation/rolling_transcription.dart';
import 'package:buzz/shared/dictation/voice_dictation.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _rate = dictationSampleRate;

/// Speech-like PCM: a tone with a 300 ms pause every 7 s.
Uint8List _speech(Duration length) {
  final samples = _rate * length.inMilliseconds ~/ 1000;
  final data = ByteData(samples * 2);
  for (var i = 0; i < samples; i++) {
    final inPause = (i % (7 * _rate)) > (7 * _rate - _rate * 3 ~/ 10);
    final v = inPause ? 0.0 : 0.3 * math.sin(2 * math.pi * 440 * i / _rate);
    data.setInt16(i * 2, (v * 32767).round(), Endian.little);
  }
  return data.buffer.asUint8List();
}

int _wavSamples(Uint8List wav) => (wav.length - 44) ~/ 2;

/// Feeds [pcm] in recorder-sized chunks (odd sizes on purpose), letting
/// [step] of fake time pass per chunk so pieces go out while "talking".
void _talk(
  FakeAsync async,
  RollingTranscription rolling,
  Uint8List pcm, {
  int chunk = 3201,
}) {
  for (var at = 0; at < pcm.length; at += chunk) {
    rolling.add(
      Uint8List.sublistView(pcm, at, math.min(pcm.length, at + chunk)),
    );
    async.elapse(const Duration(milliseconds: 100));
  }
}

void main() {
  test('cuts each piece at the quietest moment between 8 and 15 s', () {
    fakeAsync((async) {
      final wavs = <Uint8List>[];
      final rolling = RollingTranscription(
        transcribe: (wav) async {
          wavs.add(wav);
          return 'x';
        },
      );
      // 20 s of tone with one quiet spot at 11.0-11.3 s.
      final pcm = tonePcm(const Duration(seconds: 20));
      final quiet = ByteData.sublistView(pcm);
      for (var i = 11 * _rate; i < 11 * _rate + _rate * 3 ~/ 10; i++) {
        quiet.setInt16(i * 2, 0, Endian.little);
      }
      _talk(async, rolling, pcm);
      expect(wavs, hasLength(1), reason: 'sent while still talking');
      final cut = _wavSamples(wavs.single) / _rate;
      expect(cut, inInclusiveRange(11.0, 11.3));
      String? text;
      rolling.finish().then((t) => text = t);
      async.flushMicrotasks();
      expect(text, 'x x');
      expect(
        wavs.map(_wavSamples).reduce((a, b) => a + b),
        pcm.length ~/ 2,
        reason: 'no audio dropped at the cut',
      );
    });
  });

  for (final length in const [
    Duration(seconds: 10),
    Duration(seconds: 45),
    Duration(minutes: 3),
    Duration(minutes: 10),
  ]) {
    test('${length.inSeconds} s: every piece, in order, none lost, '
        'out-of-order replies', () {
      fakeAsync((async) {
        final random = math.Random(length.inSeconds);
        var calls = 0;
        var samples = 0;
        final rolling = RollingTranscription(
          transcribe: (wav) async {
            final n = ++calls;
            samples += _wavSamples(wav);
            expect(_wavSamples(wav), lessThanOrEqualTo(15 * _rate));
            await Future<void>.delayed(
              Duration(milliseconds: random.nextInt(8000)),
            );
            return 'segment $n';
          },
        );
        final pcm = _speech(length);
        _talk(async, rolling, pcm);
        final sentWhileTalking = calls;
        String? text;
        rolling.finish().then((t) => text = t);
        async.elapse(const Duration(seconds: 10));
        expect(text, isNotNull, reason: 'stop waits only for the last pieces');
        final expected = [for (var i = 1; i <= calls; i++) 'segment $i'];
        expect(text, expected.join(' '));
        expect(samples, pcm.length ~/ 2);
        expect(rolling.progress.value, (done: calls, total: calls));
        if (length > const Duration(seconds: 15)) {
          expect(sentWhileTalking, greaterThan(0));
          expect(calls, greaterThanOrEqualTo(length.inSeconds ~/ 15));
        }
      });
    });
  }

  test('a slow network (20 s a reply): stopping lands within two replies', () {
    fakeAsync((async) {
      var calls = 0;
      final rolling = RollingTranscription(
        transcribe: (wav) async {
          final n = ++calls;
          await Future<void>.delayed(const Duration(seconds: 20));
          return 'p$n';
        },
      );
      _talk(async, rolling, _speech(const Duration(minutes: 3)));
      String? text;
      rolling.finish().then((t) => text = t);
      async.elapse(const Duration(seconds: 41));
      expect(text, [for (var i = 1; i <= calls; i++) 'p$i'].join(' '));
    });
  });

  test('a request that never answers times out and is sent again', () {
    fakeAsync((async) {
      var calls = 0;
      final rolling = RollingTranscription(
        transcribe: (wav) {
          calls++;
          return calls == 1 ? Completer<String>().future : Future.value('ok');
        },
      );
      _talk(async, rolling, _speech(const Duration(seconds: 5)));
      String? text;
      rolling.finish().then((t) => text = t);
      async.elapse(const Duration(seconds: 74));
      expect(text, isNull);
      async.elapse(const Duration(seconds: 3));
      expect(text, 'ok');
    });
  });

  test(
    'the network drops mid-take and comes back: Stop sends what failed, no Retry needed, nothing lost',
    () {
      fakeAsync((async) {
        var offline = false;
        final rolling = RollingTranscription(
          transcribe: (wav) async {
            if (offline) throw Exception('offline');
            return 'w${_wavSamples(wav)}';
          },
        );
        final pcm = _speech(const Duration(minutes: 3));
        final third = (pcm.length ~/ 3) & ~1;
        _talk(async, rolling, Uint8List.sublistView(pcm, 0, third));
        offline = true; // a 60 s outage: pieces run out of attempts
        _talk(async, rolling, Uint8List.sublistView(pcm, third, third * 2));
        offline = false;
        _talk(async, rolling, Uint8List.sublistView(pcm, third * 2));
        String? text;
        rolling.finish().then((t) => text = t);
        async.elapse(const Duration(seconds: 30));
        expect(text, isNotNull);
        final total = text!
            .split(' ')
            .map((w) => int.parse(w.substring(1)))
            .reduce((a, b) => a + b);
        expect(total, pcm.length ~/ 2, reason: 'every piece, in order');
      });
    },
  );

  test('a long outage keeps the recording; Retry finishes it', () {
    fakeAsync((async) {
      var offline = true;
      var calls = 0;
      final rolling = RollingTranscription(
        transcribe: (wav) async {
          calls++;
          if (offline) throw Exception('offline');
          return 'back';
        },
      );
      _talk(async, rolling, _speech(const Duration(seconds: 45)));
      Object? failed;
      rolling.finish().then<void>((_) {}, onError: (Object e) => failed = e);
      async.elapse(const Duration(minutes: 2));
      expect(failed, isA<RollingTranscriptionFailed>());
      final pieces = rolling.progress.value.total;
      expect(pieces, greaterThan(1));
      expect(rolling.keptPieces, pieces, reason: 'the audio is kept');
      offline = false;
      String? text;
      rolling.retry().then((t) => text = t);
      async.elapse(const Duration(seconds: 1));
      expect(text, List.filled(pieces, 'back').join(' '));
      expect(rolling.keptPieces, 0);
      expect(calls, greaterThan(2));
    });
  });

  test('requests that hang: failed within the 90 s budget, Retry lands', () {
    fakeAsync((async) {
      var hang = true;
      final rolling = RollingTranscription(
        transcribe: (wav) =>
            hang ? Completer<String>().future : Future.value('done'),
      );
      _talk(async, rolling, _speech(const Duration(seconds: 30)));
      Object? failed;
      rolling.finish().then<void>((_) {}, onError: (Object e) => failed = e);
      async.elapse(const Duration(seconds: 89));
      expect(failed, isNull, reason: 'still within the budget');
      async.elapse(const Duration(seconds: 2));
      expect(failed, isA<RollingTranscriptionFailed>());
      final pieces = rolling.progress.value.total;
      expect(rolling.keptPieces, pieces);
      hang = false;
      String? text;
      rolling.retry().then((t) => text = t);
      async.flushMicrotasks();
      expect(text, List.filled(pieces, 'done').join(' '));
    });
  });

  test('a late answer after a give-up, then a failed retry, loses nothing', () {
    fakeAsync((async) {
      // First round's requests hang past the budget; Retry's requests fail;
      // then the first round's answers arrive late. (Review, 2026-11-30:
      // this used to leave pieces failed with no audio, forever.)
      final late = <Completer<String>>[];
      var round = 1;
      final rolling = RollingTranscription(
        transcribe: (wav) {
          if (round == 1) {
            final c = Completer<String>();
            late.add(c);
            return c.future;
          }
          if (round == 2) return Future.error(Exception('offline'));
          return Future.value('done');
        },
      );
      _talk(async, rolling, _speech(const Duration(seconds: 30)));
      Object? failed;
      rolling.finish().then<void>((_) {}, onError: (Object e) => failed = e);
      async.elapse(const Duration(seconds: 91));
      expect(failed, isA<RollingTranscriptionFailed>());
      final pieces = rolling.progress.value.total;
      round = 2;
      String? text;
      Object? again;
      rolling.retry().then<void>(
        (t) {
          text = t;
        },
        onError: (Object e) {
          again = e;
        },
      );
      async.flushMicrotasks();
      for (final c in late) {
        c.complete('done');
      }
      async.elapse(const Duration(seconds: 120));
      round = 3;
      if (text == null) {
        again = null;
        rolling.retry().then<void>(
          (t) {
            text = t;
          },
          onError: (Object e) {
            again = e;
          },
        );
        async.elapse(const Duration(seconds: 30));
      }
      expect(again, isNull);
      expect(text, List.filled(pieces, 'done').join(' '));
    });
  });

  test('an error retrying cannot fix (signed out) stops at once', () {
    fakeAsync((async) {
      var calls = 0;
      final rolling = RollingTranscription(
        transcribe: (wav) async {
          calls++;
          throw StateError('signed out');
        },
        isPermanent: (e) => e is StateError,
      );
      _talk(async, rolling, _speech(const Duration(seconds: 5)));
      Object? failed;
      rolling.finish().then<void>((_) {}, onError: (Object e) => failed = e);
      async.flushMicrotasks();
      expect(failed, isA<RollingTranscriptionFailed>());
      expect(calls, 1);
    });
  });

  test('cancel drops everything, even replies already on their way', () {
    fakeAsync((async) {
      final rolling = RollingTranscription(
        transcribe: (wav) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return 'late';
        },
      );
      _talk(async, rolling, _speech(const Duration(seconds: 40)));
      Object? outcome;
      rolling.finish().then<void>(
        (t) => outcome = t,
        onError: (Object e) => outcome = e,
      );
      rolling.cancel();
      async.elapse(const Duration(seconds: 10));
      expect(outcome, isA<RollingTranscriptionCancelled>());
      expect(rolling.keptPieces, 0);
    });
  });

  test('silence is never sent (no invented words)', () {
    fakeAsync((async) {
      var calls = 0;
      final rolling = RollingTranscription(
        transcribe: (wav) async {
          calls++;
          return 'Thank you.';
        },
      );
      _talk(async, rolling, Uint8List(_rate * 2 * 40));
      String? text;
      rolling.finish().then((t) => text = t);
      async.flushMicrotasks();
      expect(text, '');
      expect(calls, 0);
    });
  });

  testWidgets('the session keeps the screen awake only while listening', (
    tester,
  ) async {
    final calls = <Object?>[];
    const channel = MethodChannel('test/keep_awake');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.arguments);
      return null;
    });
    await tester.runAsync(() async {
      final session = DictationSession(
        dictation: _Mic(),
        transcribe: (wav) async => 'hello',
        keepAwake: const KeepAwake(channel),
      );
      await session.start();
      await Future<void>.delayed(Duration.zero);
      expect(calls, [true]);
      expect(await session.stop(), 'hello');
      expect(calls, [true, false]);
      await session.dispose();
      expect(calls, [true, false], reason: 'off once, not twice');
    });
  });
}

class _Mic implements VoiceDictation {
  final _audio = StreamController<Uint8List>();
  @override
  Stream<double> get levels => const Stream.empty();
  @override
  Stream<Uint8List> get audio => _audio.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {
    _audio.add(tonePcm(const Duration(seconds: 1)));
    await _audio.close();
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}
