// Driver ops for the "Send means sent" cases: send photos the way the
// composer hands them to the outbox (the system photo picker can't be driven
// from a test), and read what the outbox still holds.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/outbox/outbox_provider.dart';
import 'package:buzz/features/channels/send_message_provider.dart';
import 'package:flutter/material.dart';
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
