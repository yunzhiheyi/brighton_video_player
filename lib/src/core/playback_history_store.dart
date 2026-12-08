import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../controller.dart';

/// Persistence contract for storing and restoring per-video playback positions.
abstract class BrightonPlaybackHistoryStore {
  Future<Duration?> readPosition(String mediaKey);
  Future<void> writePosition(String mediaKey, Duration position);
  Future<void> removePosition(String mediaKey);
  Future<void> clear();
}

/// Lightweight in-memory LRU implementation of [BrightonPlaybackHistoryStore].
class MemoryPlaybackHistoryStore implements BrightonPlaybackHistoryStore {
  MemoryPlaybackHistoryStore({this.maxEntries = 200})
    : assert(maxEntries > 0, 'maxEntries must be positive');

  final int maxEntries;
  final LinkedHashMap<String, int> _entries = LinkedHashMap<String, int>();

  @override
  Future<Duration?> readPosition(String mediaKey) async {
    final ms = _entries.remove(mediaKey);
    if (ms == null) return null;
    _entries[mediaKey] = ms;
    return Duration(milliseconds: ms);
  }

  @override
  Future<void> writePosition(String mediaKey, Duration position) async {
    final ms = position.inMilliseconds;
    if (ms <= 0) {
      _entries.remove(mediaKey);
      return;
    }
    _entries.remove(mediaKey);
    _entries[mediaKey] = ms;
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  @override
  Future<void> removePosition(String mediaKey) async {
    _entries.remove(mediaKey);
  }

  @override
  Future<void> clear() async {
    _entries.clear();
  }
}

/// JSON file-backed persistent implementation of [BrightonPlaybackHistoryStore]
/// with zero third-party dependencies.
class FilePlaybackHistoryStore implements BrightonPlaybackHistoryStore {
  FilePlaybackHistoryStore({required this.file, this.maxEntries = 300})
    : assert(maxEntries > 0, 'maxEntries must be positive');

  final File file;
  final int maxEntries;
  final LinkedHashMap<String, int> _entries = LinkedHashMap<String, int>();
  bool _loaded = false;
  Future<void> _ioChain = Future.value();

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is String && value is num && value > 0) {
          _entries[key] = value.toInt();
        }
      }
      _trim();
    } catch (_) {
      _entries.clear();
    }
  }

  void _trim() {
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  Future<void> _persist() {
    final snapshot = Map<String, int>.from(_entries);
    _ioChain = _ioChain.then((_) async {
      try {
        await file.parent.create(recursive: true);
        final temp = File('${file.path}.tmp');
        await temp.writeAsString(jsonEncode(snapshot), flush: true);
        await temp.rename(file.path);
      } catch (_) {}
    });
    return _ioChain;
  }

  @override
  Future<Duration?> readPosition(String mediaKey) async {
    await _ensureLoaded();
    final ms = _entries.remove(mediaKey);
    if (ms == null) return null;
    _entries[mediaKey] = ms;
    return Duration(milliseconds: ms);
  }

  @override
  Future<void> writePosition(String mediaKey, Duration position) async {
    await _ensureLoaded();
    final ms = position.inMilliseconds;
    if (ms <= 0) {
      if (_entries.remove(mediaKey) != null) await _persist();
      return;
    }
    _entries.remove(mediaKey);
    _entries[mediaKey] = ms;
    _trim();
    await _persist();
  }

  @override
  Future<void> removePosition(String mediaKey) async {
    await _ensureLoaded();
    if (_entries.remove(mediaKey) != null) {
      await _persist();
    }
  }

  @override
  Future<void> clear() async {
    await _ensureLoaded();
    if (_entries.isEmpty) return;
    _entries.clear();
    await _persist();
  }
}

/// Automatically restores and persists playback progress for a
/// [BrightonVideoController].
///
/// Clears the saved entry once playback finishes (or enters the trailing
/// [completionThreshold] window) so replaying a finished video starts at 0:00.
class BrightonPlaybackHistoryBinder {
  BrightonPlaybackHistoryBinder({
    required this.store,
    this.minResumeThreshold = const Duration(seconds: 3),
    this.completionThreshold = const Duration(seconds: 5),
    this.saveInterval = const Duration(seconds: 2),
  });

  final BrightonPlaybackHistoryStore store;
  final Duration minResumeThreshold;
  final Duration completionThreshold;
  final Duration saveInterval;

  BrightonVideoController? _controller;
  String? _mediaKey;
  bool _restored = false;
  bool _wasPlaying = false;
  DateTime _lastSavedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Binds this tracker to [controller] under [mediaKey] (defaults to `sourceUrl`).
  Future<void> attach(
    BrightonVideoController controller, {
    String? mediaKey,
  }) async {
    await detach();
    _controller = controller;
    _mediaKey = mediaKey ?? controller.sourceUrl;
    _restored = false;
    _wasPlaying = controller.isPlaying;
    _lastSavedAt = DateTime.fromMillisecondsSinceEpoch(0);
    controller.addListener(_onControllerChanged);
    await _tryRestore();
  }

  Future<void> _tryRestore() async {
    final controller = _controller;
    final key = _mediaKey;
    if (controller == null ||
        key == null ||
        _restored ||
        controller.isDisposed) {
      return;
    }
    _restored = true;
    final saved = await store.readPosition(key);
    if (saved == null ||
        saved < minResumeThreshold ||
        !identical(controller, _controller) ||
        controller.isDisposed) {
      return;
    }
    final duration = controller.duration;
    if (duration > Duration.zero && duration - saved <= completionThreshold) {
      unawaited(store.removePosition(key));
      return;
    }
    await controller.seekTo(saved);
  }

  void _onControllerChanged() {
    final controller = _controller;
    final key = _mediaKey;
    if (controller == null || key == null || controller.isDisposed) return;

    if (controller.isCompleted) {
      _wasPlaying = false;
      unawaited(store.removePosition(key));
      return;
    }

    final isPlaying = controller.isPlaying;
    final pausedNow = _wasPlaying && !isPlaying;
    _wasPlaying = isPlaying;

    final now = DateTime.now();
    if (pausedNow || now.difference(_lastSavedAt) >= saveInterval) {
      _lastSavedAt = now;
      unawaited(_saveSnapshot(controller, key));
    }
  }

  Future<void> _saveSnapshot(
    BrightonVideoController controller,
    String key,
  ) async {
    final position = controller.position;
    final duration = controller.duration;
    if (position < minResumeThreshold) return;
    if (duration > Duration.zero &&
        duration - position <= completionThreshold) {
      await store.removePosition(key);
      return;
    }
    await store.writePosition(key, position);
  }

  /// Flushes the latest playback position and detaches from the controller.
  Future<void> detach() async {
    final controller = _controller;
    final key = _mediaKey;
    _controller = null;
    _mediaKey = null;
    if (controller == null) return;
    controller.removeListener(_onControllerChanged);
    if (key != null && !controller.isDisposed && !controller.isCompleted) {
      await _saveSnapshot(controller, key);
    }
  }

  Future<void> dispose() => detach();
}
