import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Optional routing hints, never evidence that cached media remains available.
/// Kept outside the SDK's media directory to avoid restoring them as segments.
class PlaybackHintStore {
  PlaybackHintStore(this.file, {required this.segmentBytes});
  final File file;
  final int segmentBytes;
  Future<void> _writes = Future.value();
  static final _digest = RegExp(r'^[a-f0-9]{64}$');

  Future<List<String>> load() async {
    try {
      if ((await file.stat()).size > 16384) return [];
      final data = jsonDecode(await file.readAsString());
      if (data is! Map ||
          data['schema'] != 1 ||
          data['segmentBytes'] != segmentBytes ||
          data['keys'] is! List) {
        return [];
      }
      final keys = data['keys'] as List;
      if (keys.length > 128 ||
          keys.any((k) => k is! String || !_digest.hasMatch(k))) {
        return [];
      }
      return keys.cast<String>();
    } catch (_) {
      return []; // Missing/corrupt/unwritable optional hints never block playback.
    }
  }

  Future<void> save(Iterable<String> keys) {
    final snapshot = keys.where(_digest.hasMatch).toList();
    final bounded = snapshot.length > 128
        ? snapshot.sublist(snapshot.length - 128)
        : snapshot;
    final encoded = jsonEncode({
      'schema': 1,
      'segmentBytes': segmentBytes,
      'keys': bounded,
    });
    _writes = _writes.then((_) async {
      final temp = File('${file.path}.tmp');
      try {
        await file.parent.create(recursive: true);
        await temp.writeAsString(encoded, flush: true);
        await temp.rename(file.path);
      } catch (_) {
        // This sidecar is only a hint; origin/cache fallback remains authoritative.
      } finally {
        try {
          if (await temp.exists()) await temp.delete();
        } catch (_) {}
      }
    });
    return _writes;
  }
}
