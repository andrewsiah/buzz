import 'package:flutter/foundation.dart';

/// Byte progress (0 to 1) of uploads in flight, keyed by the local file
/// being sent, so a just-sent photo can draw a ring until its upload lands.
///
/// An entry exists only while its upload runs: [begin] adds it, [report]
/// moves it forward (never back, so a retry doesn't rewind the ring) and
/// [end] removes it. Listeners hear about every change of at least 1%.
class UploadProgress extends ChangeNotifier {
  UploadProgress._();

  static final instance = UploadProgress._();

  final Map<String, double> _values = {};

  /// The value each key's listeners last heard, so slow 64 KB steps of a
  /// big file still add up to a redraw every 1%.
  final Map<String, double> _shown = {};

  /// The progress of the upload of [key], or null when none is running.
  double? of(String key) => _values[key];

  void begin(String key) {
    if (_values.containsKey(key)) return;
    _values[key] = 0;
    _shown[key] = 0;
    notifyListeners();
  }

  /// Ignored for a [key] with no upload running.
  void report(String key, double value) {
    final previous = _values[key];
    if (previous == null) return;
    final next = value.clamp(0.0, 1.0);
    if (next <= previous) return;
    _values[key] = next;
    if (next - (_shown[key] ?? 0) >= 0.01 || next == 1) {
      _shown[key] = next;
      notifyListeners();
    }
  }

  void end(String key) {
    _shown.remove(key);
    if (_values.remove(key) != null) notifyListeners();
  }

  @visibleForTesting
  void clearForTest() {
    _values.clear();
    _shown.clear();
  }
}
