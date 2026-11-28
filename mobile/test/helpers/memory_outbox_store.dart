import 'dart:io';

import 'package:buzz/features/channels/outbox/outbox_item.dart';
import 'package:buzz/features/channels/outbox/outbox_store.dart';

/// Disk-free outbox for widget tests (real file IO does not complete inside
/// `testWidgets`' fake async zone). Shared by "relaunches" in a test to stand
/// in for what stays on disk.
class MemoryOutboxStore extends OutboxStore {
  final Map<String, OutboxItem> items = {};
  int saves = 0;

  @override
  Future<Directory> mediaDir(String itemId) async =>
      Directory('${Directory.systemTemp.path}/outbox-test/$itemId');

  @override
  Future<void> save(OutboxItem item) async {
    saves++;
    items[item.id] = item;
  }

  @override
  Future<List<OutboxItem>> loadAll() async =>
      items.values.toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));

  @override
  Future<void> delete(String itemId) async => items.remove(itemId);

  @override
  Future<void> pruneMedia(
    Set<String> liveIds, {
    Duration keep = const Duration(days: 2),
  }) async {}
}
