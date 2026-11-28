import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'outbox_item.dart';

/// Keeps outbox items on disk: one JSON file per message plus a folder with
/// copies of its files, under Application Support (not purged by iOS like
/// caches/tmp). Writes go through a temp file and rename so a kill mid-write
/// leaves the previous version.
class OutboxStore {
  final Future<Directory> Function() _root;

  OutboxStore({Future<Directory> Function()? root})
    : _root = root ?? _defaultRoot;

  static Future<Directory> _defaultRoot() async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/snack-outbox');
  }

  Future<Directory> _items() async {
    final dir = Directory('${(await _root()).path}/items');
    await dir.create(recursive: true);
    return dir;
  }

  /// Folder that holds the copied files of [itemId].
  Future<Directory> mediaDir(String itemId) async {
    final dir = Directory('${(await _root()).path}/media/$itemId');
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> save(OutboxItem item) async {
    final dir = await _items();
    final file = File('${dir.path}/${item.id}.json');
    final tmp = File(
      '${dir.path}/${item.id}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await tmp.writeAsString(jsonEncode(item.toJson()), flush: true);
    await tmp.rename(file.path);
  }

  Future<List<OutboxItem>> loadAll() async {
    final root = await _root();
    final dir = await _items();
    final items = <OutboxItem>[];
    await for (final entry in dir.list()) {
      if (entry is! File || !entry.path.endsWith('.json')) continue;
      try {
        final json = jsonDecode(await entry.readAsString());
        final item = OutboxItem.fromJson(json as Map<String, dynamic>);
        items.add(_rebased(item, root.path));
      } catch (_) {
        // A file we cannot read is kept for inspection, never deleted.
      }
    }
    items.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return items;
  }

  /// Removes the record once the relay accepted it. The copied files stay a
  /// while (see [pruneMedia]) so the sent bubble keeps drawing them locally.
  Future<void> delete(String itemId) async {
    final dir = await _items();
    final file = File('${dir.path}/$itemId.json');
    if (await file.exists()) await file.delete();
  }

  /// Deletes copied files of messages that are no longer in the outbox and
  /// are older than [keep].
  Future<void> pruneMedia(
    Set<String> liveIds, {
    Duration keep = const Duration(days: 2),
  }) async {
    final media = Directory('${(await _root()).path}/media');
    if (!await media.exists()) return;
    final cutoff = DateTime.now().subtract(keep);
    await for (final entry in media.list()) {
      if (entry is! Directory) continue;
      final id = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (liveIds.contains(id)) continue;
      try {
        if ((await entry.stat()).modified.isBefore(cutoff)) {
          await entry.delete(recursive: true);
        }
      } on FileSystemException {
        // Best effort.
      }
    }
  }

  /// iOS moves the app's container (its path has a per-install id) across
  /// updates and reinstalls, so a saved absolute path can go stale. Files
  /// always live under `<root>/media/<id>/`; point them at today's root.
  static OutboxItem _rebased(OutboxItem item, String root) {
    const marker = '/snack-outbox/';
    var changed = false;
    final attachments = [
      for (final a in item.attachments)
        () {
          final at = a.path.lastIndexOf(marker);
          if (at < 0) return a;
          final path = '$root/${a.path.substring(at + marker.length)}';
          if (path == a.path) return a;
          changed = true;
          return a.withPath(path);
        }(),
    ];
    return changed ? item.copyWith(attachments: attachments) : item;
  }
}
