import 'dart:io';

import 'package:buzz/features/channels/outbox/outbox_item.dart';
import 'package:buzz/features/channels/outbox/outbox_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a saved message survives the app container moving (iOS reinstall '
      'or update) and a torn write', () async {
    final base = await Directory.systemTemp.createTemp('outbox-store');
    addTearDown(() => base.delete(recursive: true));
    final before = OutboxStore(
      root: () async => Directory('${base.path}/old-container/snack-outbox'),
    );
    final media = await before.mediaDir('m1');
    final item = OutboxItem(
      id: 'm1',
      communityKey: 'https://relay.example.org|abc',
      channelId: 'c1',
      personal: false,
      kind: 9,
      createdAt: 1,
      text: 'hi',
      tags: const [],
      attachments: [
        OutboxAttachment(
          path: '${media.path}/0.jpg',
          kind: OutboxAttachmentKind.image,
        ),
      ],
    );
    await before.save(item);
    // The container moved: same files, new absolute prefix.
    await Directory(
      '${base.path}/old-container',
    ).rename('${base.path}/new-container');
    // A write that was killed before its rename leaves only a temp file.
    final after = OutboxStore(
      root: () async => Directory('${base.path}/new-container/snack-outbox'),
    );
    await File(
      '${base.path}/new-container/snack-outbox/items/m1.123.tmp',
    ).writeAsString('{');
    final loaded = await after.loadAll();
    expect(
      loaded.single.attachments.single.path,
      '${base.path}/new-container/snack-outbox/media/m1/0.jpg',
    );
    expect(loaded.single.text, 'hi');
  });
}
