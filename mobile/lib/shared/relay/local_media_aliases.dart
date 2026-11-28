import 'dart:io';

/// Media URLs that this device can draw from a local file.
///
/// A message sent with photos shows at once from the copies in the outbox,
/// first under a stand-in URL and, after upload, under its real relay URL.
/// Both resolve to the same file, so the bubble never blanks or re-downloads
/// what the user just picked.
class LocalMediaAliases {
  LocalMediaAliases._();

  static final Map<String, String> _paths = {};
  static const _max = 512;

  static void register(String url, String path) {
    _paths
      ..remove(url)
      ..[url] = path;
    while (_paths.length > _max) {
      _paths.remove(_paths.keys.first);
    }
  }

  /// The local file for [url], or null when there is none (or it is gone).
  static String? pathFor(String url) {
    final path = _paths[url];
    if (path == null) return null;
    if (!File(path).existsSync()) {
      _paths.remove(url);
      return null;
    }
    return path;
  }

  static void clearForTest() => _paths.clear();
}
