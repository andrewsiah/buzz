// Driver ops for the "Send means sent" cases: send photos the way the
// composer hands them to the outbox (the system photo picker can't be driven
// from a test), and read what the outbox still holds.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/outbox/outbox_provider.dart';
import 'package:buzz/features/channels/send_message_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

Future<Map<String, dynamic>?> runOutboxOp(
  WidgetTester tester,
  Map<String, dynamic> cmd,
) async {
  switch (cmd['op']) {
    case 'outbox_send':
      final page = tester.widget<ChannelDetailPage>(
        find.byType(ChannelDetailPage).last,
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
      );
      final id = newOutboxId();
      final dir = await container.read(outboxStoreProvider).mediaDir(id);
      final photos = <OutboxAttachment>[];
      final count = (cmd['photos'] as int?) ?? 0;
      for (var i = 0; i < count; i++) {
        final path = '${dir.path}/$i.png';
        await File(path).writeAsBytes(await _photo(i, '${cmd['text']}'));
        photos.add(
          OutboxAttachment(
            path: path,
            kind: OutboxAttachmentKind.image,
            filename: 'photo-$i.png',
            width: 600,
            height: 800,
          ),
        );
      }
      await container
          .read(sendMessageProvider)
          .call(
            channelId: page.channel.id,
            channel: page.channel,
            content: '${cmd['text']}',
            attachments: photos,
            outboxId: id,
          );
      await tester.pump(const Duration(milliseconds: 100));
      return {'ok': true, 'id': id};
    case 'attach_file':
      // Puts a photo file from the Mac (the simulator shares its disk) in the
      // composer through the keyboard-insert path, the closest drivable
      // stand-in for the photo picker. The first one starts the clock.
      final field = find.byType(EditableText).hitTestable();
      if (field.evaluate().isEmpty) return {'ok': false, 'error': 'no field'};
      final bytes = await File('${cmd['path']}').readAsBytes();
      _timing ??= _SendTiming();
      tester
          .state<EditableTextState>(field.first)
          .insertContent(
            KeyboardInsertedContent(
              mimeType: '${cmd['mime'] ?? 'image/jpeg'}',
              uri: 'snack-e2e://${cmd['path'].hashCode}.jpg',
              data: bytes,
            ),
          );
      await _pump(
        tester,
        Duration(milliseconds: (cmd['settle'] as int?) ?? 300),
      );
      return {'ok': true, 'bytes': bytes.length};
    case 'pick_photos':
      // The real photo-pick path: opens the composer's native attachment
      // popover, then hands Dart the same `photosSelected` call the native
      // photo grid sends after a pick, with temp copies of the given Mac
      // files (the picker gives temp files too). The pick starts the clock.
      final picked = await _pickPhotos(tester, cmd);
      if (picked == null) {
        return {'ok': false, 'error': 'no attachment trigger'};
      }
      return {
        'ok': true,
        'bytes': picked,
        'count': (cmd['paths'] as List).length,
      };
    case 'timed_send':
      // Taps Send on what's attached; times pick -> bubble on screen ("sent")
      // and pick -> relay accepted it (the outbox lets go, "delivered").
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
      );
      // With `paths`, picks them first and taps Send straight after.
      if (cmd['paths'] != null && await _pickPhotos(tester, cmd) == null) {
        return {'ok': false, 'error': 'no attachment trigger'};
      }
      final timing = _timing ??= _SendTiming();
      final before = container.read(outboxProvider).keys.toSet();
      final tapMs = timing.clock.elapsedMilliseconds;
      await tester.tap(
        find
            .byWidgetPredicate((w) => w is Icon && w.icon?.codePoint == 0xEA25)
            .last,
      );
      // The driver types the text before this; the bubble shows it. Only
      // RichText counts: textContaining also matches the composer's own
      // EditableText, which still holds the text right after the tap.
      final text = '${cmd['text']}';
      final bubble = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains(text),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 16));
        if (bubble.evaluate().isNotEmpty) break;
      }
      timing.sentMs = timing.clock.elapsedMilliseconds;
      final ids = container.read(outboxProvider).keys.toSet()
        ..removeAll(before);
      timing.id = ids.isEmpty ? null : ids.first;
      timing.watch(container);
      _timing = null;
      _last = timing;
      return {
        'ok': true,
        'tapMs': tapMs,
        'sentMs': timing.sentMs,
        'found': bubble.evaluate().isNotEmpty,
        'id': timing.id,
      };
    case 'timing':
      final t = _last;
      final rings = find
          .byWidgetPredicate(
            (w) => w.runtimeType.toString() == 'UploadProgressRing',
          )
          .evaluate()
          .length;
      return {
        'ok': true,
        'sentMs': t?.sentMs,
        'deliveredMs': t?.deliveredMs,
        'rings': rings,
      };
    case 'outbox_state':
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
      );
      final items = container.read(outboxProvider).values;
      return {
        'ok': true,
        'pending': items.length,
        'failed': items.where((i) => i.failed).length,
        'errors': [for (final i in items) ?i.lastError],
      };
  }
  return null;
}

/// Pick -> sent -> delivered clock for one send.
class _SendTiming {
  final clock = Stopwatch()..start();
  int? sentMs;
  int? deliveredMs;
  String? id;

  void watch(ProviderContainer container) {
    if (id == null) return;
    Timer.periodic(const Duration(milliseconds: 25), (timer) {
      if (!container.read(outboxProvider).containsKey(id)) {
        deliveredMs = clock.elapsedMilliseconds;
        timer.cancel();
      }
    });
  }
}

_SendTiming? _timing;
_SendTiming? _last;

Future<void> _pump(WidgetTester tester, Duration d) async {
  final end = DateTime.now().add(d);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Picks [cmd]'s `paths` (see the pick_photos op); the total bytes, or null
/// when the composer has no attachment button.
Future<int?> _pickPhotos(WidgetTester tester, Map<String, dynamic> cmd) async {
  final trigger = find
      .byKey(const ValueKey('attachment-trigger-closed'))
      .hitTestable();
  if (trigger.evaluate().isEmpty) return null;
  await tester.tap(trigger.first, warnIfMissed: false);
  await _pump(tester, const Duration(milliseconds: 700));
  final picked = <String>[];
  var total = 0;
  for (final source in (cmd['paths'] as List).cast<String>()) {
    final copy =
        '${Directory.systemTemp.path}/e2e-pick-${DateTime.now().microsecondsSinceEpoch}.jpg';
    await File(source).copy(copy);
    total += await File(copy).length();
    picked.add(copy);
  }
  _timing ??= _SendTiming();
  const channel = 'buzz/native_attachment_popover';
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel,
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('photosSelected', picked),
    ),
    (_) {},
  );
  try {
    await const MethodChannel(channel).invokeMethod<void>('dismiss');
  } on PlatformException {
    // Already gone.
  } on MissingPluginException {
    // No native popover to dismiss.
  }
  await _pump(tester, Duration(milliseconds: (cmd['settle'] as int?) ?? 300));
  return total;
}

/// A distinct, real image for each photo.
Future<List<int>> _photo(int index, String label) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const colors = [Color(0xFFE57373), Color(0xFF64B5F6), Color(0xFF81C784)];
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 600, 800),
    Paint()..color = colors[index % colors.length],
  );
  final text = TextPainter(
    text: TextSpan(
      text: 'photo ${index + 1}\n$label',
      style: const TextStyle(fontSize: 40, color: Color(0xFFFFFFFF)),
    ),
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: 560);
  text.paint(canvas, const Offset(20, 340));
  final image = await recorder.endRecording().toImage(600, 800);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  return bytes!.buffer.asUint8List();
}
