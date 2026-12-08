import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'range_protocol.dart';
import 'resource.dart';

class CachedRange {
  const CachedRange({required this.info, required this.bytes});
  final RangeResponseInfo info;
  final Uint8List bytes;
}

/// Lightweight presence metadata returned by [SpanPresenceCache.hasSpan]
/// without reading span bytes into memory or recomputing SHA-256.
class SpanPresence {
  const SpanPresence({required this.totalLength, required this.length});

  final int totalLength;
  final int length;
}

/// Snapshot of disk usage and budget utilization for [FileSpanCache].
class SpanCacheStats {
  const SpanCacheStats({
    required this.storedBytes,
    required this.maxStorageBytes,
    required this.entryCount,
    required this.maxEntries,
    required this.resourceCount,
    required this.quarantinedCount,
  });

  final int storedBytes;
  final int maxStorageBytes;
  final int entryCount;
  final int maxEntries;
  final int resourceCount;
  final int quarantinedCount;

  /// Ratio of used bytes to [maxStorageBytes].
  double get utilization =>
      maxStorageBytes <= 0 ? 0.0 : storedBytes / maxStorageBytes;
}

abstract class SpanCache {
  Future<CachedRange?> read(MediaSource source, ByteRange range);
  Future<void> commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  );
  Future<void> invalidate(ResourceKey key);
}

/// Optional zero-copy span presence check for [SpanCache] implementations.
abstract class SpanPresenceCache {
  Future<SpanPresence?> hasSpan(MediaSource source, ByteRange range);
}

/// Optional zero-copy cached prefix lookup for [SpanCache] implementations.
/// Returns the exclusive end offset of the longest contiguous cached prefix
/// starting at `range.start` (clamped to `range.endExclusive` and total
/// length), or `null` when no cached span covers `range.start`.
abstract class SpanPrefixCache {
  Future<int?> cachedPrefixEnd(MediaSource source, ByteRange range);
}

/// Optional priority-aware read for [SpanCache] implementations so active
/// playback/seek verifications preempt queued background prefetch reads in the
/// shared hash worker without relaxing SHA-256 verification.
abstract class PrioritizedSpanCache {
  Future<CachedRange?> readWithPriority(
    MediaSource source,
    ByteRange range, {
    required bool highPriority,
  });
}

abstract class RemovableSpanCache {
  /// Eviction is distinct from representation quarantine. It does not authorize
  /// reuse of a quarantined content version.
  Future<void> evict(ResourceKey key);
}

/// Bounded, atomic spans. One owner per directory; no cross-process writer pool.
/// The metadata rename is the commit marker; temporary/partial files are misses.
class FileSpanCache
    implements
        SpanCache,
        SpanPresenceCache,
        SpanPrefixCache,
        PrioritizedSpanCache,
        RemovableSpanCache {
  FileSpanCache(
    Directory root, {
    this.maxStorageBytes = 512 * 1024 * 1024,
    this.maxSpanBytes = 1024 * 1024,
    this.maxEntries = 1024,
    this.maxAge,
    this.lruPersistInterval = const Duration(seconds: 30),
    int? maxVerifiedHotSpans,
    bool? prioritizeActiveReads,
  }) : directory = Directory('${root.path}/brighton-spans-v1'),
       maxVerifiedHotSpans = maxVerifiedHotSpans ?? (Platform.isIOS ? 4 : 0),
       prioritizeActiveReads = prioritizeActiveReads ?? Platform.isIOS {
    if (maxStorageBytes <= 0 || maxSpanBytes <= 0 || maxEntries <= 0) {
      throw ArgumentError('Cache budgets must be positive');
    }
    if (this.maxVerifiedHotSpans < 0) {
      throw ArgumentError('maxVerifiedHotSpans must be non-negative');
    }
    if (maxAge != null && maxAge! <= Duration.zero) {
      throw ArgumentError('maxAge must be positive');
    }
  }
  static const _backgroundHashThreshold = 64 * 1024;
  final Directory directory;
  final int maxStorageBytes;
  final int maxSpanBytes;
  final int maxEntries;
  final Duration? maxAge;
  final Duration lruPersistInterval;
  final int maxVerifiedHotSpans;
  final bool prioritizeActiveReads;
  final _entries = <String, _Entry>{};
  final _quarantined = <String>{};
  final _pins = <String>{};
  final _verifiedHotSpans = <String, _VerifiedHotSpan>{};
  final _inflightVerifications = <String, _InflightVerification>{};
  final _random = Random.secure();
  Future<void>? _ready;
  Future<void> _writes = Future.value();
  int _tick = 0;
  int _diskVerificationCount = 0;
  int _hotSpanHitCount = 0;
  int get storedBytes =>
      _entries.values.fold(0, (sum, entry) => sum + entry.length);
  int get entryCount => _entries.length;
  int get debugDiskVerificationCount => _diskVerificationCount;
  int get debugHotSpanHitCount => _hotSpanHitCount;
  int get debugHotSpanCount => _verifiedHotSpans.length;

  void clearHotMemoryCache() => _verifiedHotSpans.clear();

  Future<void> _init() => _ready ??= _loadIndex();

  Future<void> _loadIndex() async {
    final path = directory.path;
    final limit = maxSpanBytes;
    final (entries, quarantined) = await _scanIndexInBackground(path, limit);
    _quarantined.addAll(quarantined);
    _entries.addAll(entries);
    for (final entry in entries.values) {
      _tick = max(_tick, entry.lastUse);
    }
    await _prune();
  }

  List<_Entry> _matchingEntries(MediaSource source, ByteRange requested) {
    final key = source.key.digest;
    return _entries.values
        .where(
          (entry) =>
              entry.key == key &&
              entry.start <= requested.start &&
              entry.end >= min(requested.endExclusive, entry.total) &&
              requested.start < entry.total &&
              (source.expectedETag == null ||
                  source.expectedETag == entry.etag),
        )
        .toList()
      ..sort((a, b) => a.length.compareTo(b.length));
  }

  /// Finds a minimal contiguous chain of cached spans that collectively cover
  /// [requested] without gaps for a consistent `(total, etag)` representation.
  List<(_Entry, int, int)>? _matchingSpanChain(
    MediaSource source,
    ByteRange requested,
  ) {
    final key = source.key.digest;
    final overlapping = _entries.values
        .where(
          (entry) =>
              entry.key == key &&
              requested.start < entry.total &&
              entry.end > requested.start &&
              entry.start < min(requested.endExclusive, entry.total) &&
              (source.expectedETag == null ||
                  source.expectedETag == entry.etag),
        )
        .toList();
    if (overlapping.isEmpty) return null;
    final starters =
        overlapping
            .where((e) => e.start <= requested.start && e.end > requested.start)
            .toList()
          ..sort((a, b) {
            final endCmp = b.end.compareTo(a.end);
            if (endCmp != 0) return endCmp;
            return b.lastUse.compareTo(a.lastUse);
          });
    if (starters.isEmpty) return null;
    final anchor = starters.first;
    final total = anchor.total;
    final etag = anchor.etag;
    final targetEnd = min(requested.endExclusive, total);
    if (targetEnd <= requested.start) return null;
    final pool = overlapping
        .where((e) => e.total == total && e.etag == etag)
        .toList();
    final chain = <(_Entry, int, int)>[];
    var cursor = requested.start;
    while (cursor < targetEnd) {
      _Entry? best;
      for (final candidate in pool) {
        if (candidate.start <= cursor && candidate.end > cursor) {
          if (best == null || candidate.end > best.end) {
            best = candidate;
          }
        }
      }
      if (best == null) return null;
      final sliceEnd = min(best.end, targetEnd);
      chain.add((best, cursor, sliceEnd));
      cursor = sliceEnd;
    }
    return chain;
  }

  /// Zero-copy span presence check: verifies in-memory index and on-disk file
  /// size via `stat()` without reading span bytes or computing SHA-256.
  @override
  Future<SpanPresence?> hasSpan(MediaSource source, ByteRange requested) async {
    source.checkAccess(DateTime.now());
    if (!source.mayPersist || _quarantined.contains(source.key.digest)) {
      return null;
    }
    await _init();
    if (_quarantined.contains(source.key.digest)) return null;
    for (final entry in _matchingEntries(source, requested)) {
      try {
        final file = File('${directory.path}/${entry.fileName}');
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file &&
            stat.size == entry.length) {
          final end = min(requested.endExclusive, entry.total);
          return SpanPresence(
            totalLength: entry.total,
            length: end - requested.start,
          );
        }
      } catch (_) {}
    }
    final chain = _matchingSpanChain(source, requested);
    if (chain != null) {
      var ok = true;
      for (final (entry, _, _) in chain) {
        try {
          final file = File('${directory.path}/${entry.fileName}');
          final stat = await file.stat();
          if (stat.type != FileSystemEntityType.file ||
              stat.size != entry.length) {
            ok = false;
            break;
          }
        } catch (_) {
          ok = false;
          break;
        }
      }
      if (ok) {
        final total = chain.first.$1.total;
        final end = min(requested.endExclusive, total);
        return SpanPresence(totalLength: total, length: end - requested.start);
      }
    }
    return null;
  }

  /// Zero-copy prefix lookup: returns the exclusive end offset of the longest
  /// contiguous on-disk cached prefix covering `[requested.start, cursor)`.
  @override
  Future<int?> cachedPrefixEnd(MediaSource source, ByteRange requested) async {
    source.checkAccess(DateTime.now());
    if (!source.mayPersist || _quarantined.contains(source.key.digest)) {
      return null;
    }
    await _init();
    final key = source.key.digest;
    if (_quarantined.contains(key)) return null;
    final overlapping = _entries.values
        .where(
          (entry) =>
              entry.key == key &&
              requested.start < entry.total &&
              entry.end > requested.start &&
              entry.start < min(requested.endExclusive, entry.total) &&
              (source.expectedETag == null ||
                  source.expectedETag == entry.etag),
        )
        .toList();
    if (overlapping.isEmpty) return null;
    final starters =
        overlapping
            .where((e) => e.start <= requested.start && e.end > requested.start)
            .toList()
          ..sort((a, b) {
            final endCmp = b.end.compareTo(a.end);
            if (endCmp != 0) return endCmp;
            return b.lastUse.compareTo(a.lastUse);
          });
    if (starters.isEmpty) return null;
    final anchor = starters.first;
    final total = anchor.total;
    final etag = anchor.etag;
    final targetEnd = min(requested.endExclusive, total);
    if (targetEnd <= requested.start) return null;
    final pool = overlapping
        .where((e) => e.total == total && e.etag == etag)
        .toList();
    var cursor = requested.start;
    while (cursor < targetEnd) {
      _Entry? best;
      for (final candidate in pool) {
        if (candidate.start <= cursor && candidate.end > cursor) {
          if (best == null || candidate.end > best.end) {
            best = candidate;
          }
        }
      }
      if (best == null) break;
      try {
        final file = File('${directory.path}/${best.fileName}');
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file ||
            stat.size != best.length) {
          break;
        }
      } catch (_) {
        break;
      }
      cursor = min(best.end, targetEnd);
    }
    return cursor > requested.start ? cursor : null;
  }

  @override
  Future<CachedRange?> read(MediaSource source, ByteRange requested) =>
      readWithPriority(source, requested, highPriority: false);

  @override
  Future<CachedRange?> readWithPriority(
    MediaSource source,
    ByteRange requested, {
    required bool highPriority,
  }) async {
    final effectiveHighPriority = prioritizeActiveReads && highPriority;
    source.checkAccess(DateTime.now());
    if (!source.mayPersist || _quarantined.contains(source.key.digest)) {
      return null;
    }
    await _init();
    final key = source.key.digest;
    if (_quarantined.contains(key)) return null;
    final candidates = _matchingEntries(source, requested);
    for (final entry in candidates) {
      _pins.add(entry.fileName);
      try {
        final bytes = await _loadVerifiedBytes(
          entry,
          highPriority: effectiveHighPriority,
        );
        if (_quarantined.contains(key)) return null;
        final now = DateTime.now();
        source.checkAccess(now);
        final nowMs = now.millisecondsSinceEpoch;
        entry.lastUse = ++_tick;
        entry.updatedAtMs = nowMs;
        _maybePersistAccessTime(entry, nowMs);
        final range = ByteRange(
          requested.start,
          min(requested.endExclusive, entry.total),
        );
        return CachedRange(
          info: RangeResponseInfo(
            range: range,
            totalLength: entry.total,
            rangeIgnored: false,
            etag: entry.etag,
            mimeType: entry.mime,
          ),
          bytes: Uint8List.sublistView(
            bytes,
            range.start - entry.start,
            range.endExclusive - entry.start,
          ).asUnmodifiableView(),
        );
      } on MediaAccessExpired {
        rethrow;
      } catch (_) {
        _entries.remove(entry.fileName);
        await _delete(entry);
      } finally {
        _pins.remove(entry.fileName);
      }
    }
    return _readStitched(
      source,
      requested,
      highPriority: effectiveHighPriority,
    );
  }

  Future<CachedRange?> _readStitched(
    MediaSource source,
    ByteRange requested, {
    required bool highPriority,
  }) async {
    final key = source.key.digest;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (_quarantined.contains(key)) return null;
      final chain = _matchingSpanChain(source, requested);
      if (chain == null || chain.length < 2) return null;
      final anchor = chain.first.$1;
      final targetEnd = min(requested.endExclusive, anchor.total);
      final output = Uint8List(targetEnd - requested.start);
      var writeOffset = 0;
      var failed = false;
      for (final (entry, _, _) in chain) {
        _pins.add(entry.fileName);
      }
      try {
        for (final (entry, sliceStart, sliceEnd) in chain) {
          try {
            final bytes = await _loadVerifiedBytes(
              entry,
              highPriority: highPriority,
            );
            if (_quarantined.contains(key)) return null;
            final sliceLen = sliceEnd - sliceStart;
            output.setRange(
              writeOffset,
              writeOffset + sliceLen,
              bytes,
              sliceStart - entry.start,
            );
            writeOffset += sliceLen;
          } on MediaAccessExpired {
            rethrow;
          } catch (_) {
            _entries.remove(entry.fileName);
            await _delete(entry);
            failed = true;
            break;
          }
        }
        if (failed) continue;
        final now = DateTime.now();
        source.checkAccess(now);
        final nowMs = now.millisecondsSinceEpoch;
        for (final (entry, _, _) in chain) {
          entry.lastUse = ++_tick;
          entry.updatedAtMs = nowMs;
          _maybePersistAccessTime(entry, nowMs);
        }
        final range = ByteRange(requested.start, targetEnd);
        return CachedRange(
          info: RangeResponseInfo(
            range: range,
            totalLength: anchor.total,
            rangeIgnored: false,
            etag: anchor.etag,
            mimeType: anchor.mime,
          ),
          bytes: output.asUnmodifiableView(),
        );
      } finally {
        for (final (entry, _, _) in chain) {
          _pins.remove(entry.fileName);
        }
      }
    }
    return null;
  }

  void _maybePersistAccessTime(_Entry entry, int nowMs) {
    final minGapMs = lruPersistInterval.inMilliseconds;
    if (nowMs - entry.lastPersistedAtMs < minGapMs) return;
    entry.lastPersistedAtMs = nowMs;
    final payload = jsonEncode(entry.toJson());
    final metadataPath = entry.metadataPath;
    final fileName = entry.fileName;
    final task = _writes.then((_) async {
      if (!identical(_entries[fileName], entry)) return;
      final metaFile = File(metadataPath);
      final temp = File('$metadataPath.lru.tmp');
      try {
        if (!await metaFile.exists()) return;
        await temp.writeAsString(payload, flush: true);
        if (!identical(_entries[fileName], entry)) {
          if (await temp.exists()) await temp.delete();
          return;
        }
        await temp.rename(metadataPath);
      } catch (_) {
        try {
          if (await temp.exists()) await temp.delete();
        } catch (_) {}
      }
    });
    _writes = task.catchError((Object _) {});
  }

  @override
  Future<void> commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  ) {
    final task = _writes.then((_) => _commit(source, info, bytes));
    _writes = task.catchError((Object _) {});
    return task;
  }

  Future<void> _commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  ) async {
    if (!source.mayPersist || _quarantined.contains(source.key.digest)) return;
    source.checkAccess(DateTime.now());
    if (bytes.length != info.range.length ||
        bytes.length > maxSpanBytes ||
        bytes.length > maxStorageBytes ||
        info.totalLength < info.range.endExclusive ||
        (source.expectedETag != null && source.expectedETag != info.etag)) {
      throw ArgumentError('Invalid or oversized cache span');
    }
    await _init();
    final key = source.key.digest;
    if (_quarantined.contains(key)) return;
    final suffix = List.generate(
      12,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final stem = '$key-${info.range.start}-${info.range.endExclusive}-$suffix';
    final data = File('${directory.path}/$stem.bin');
    final metadata = File('${directory.path}/$stem.json');
    final dataTemp = File('${data.path}.tmp');
    final metaTemp = File('${metadata.path}.tmp');
    try {
      await dataTemp.writeAsBytes(bytes, flush: true);
      final String checksum;
      if (bytes.length >= _backgroundHashThreshold) {
        checksum = await _SpanHashWorker.instance.hashBytes(bytes);
      } else {
        checksum = sha256.convert(bytes).toString();
      }
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final entry = _Entry(
        key: key,
        start: info.range.start,
        end: info.range.endExclusive,
        total: info.totalLength,
        etag: info.etag,
        mime: info.mimeType,
        checksum: checksum,
        fileName: '$stem.bin',
        metadataPath: metadata.path,
        lastUse: ++_tick,
        updatedAtMs: nowMs,
      );
      await metaTemp.writeAsString(jsonEncode(entry.toJson()), flush: true);
      if (_quarantined.contains(key)) return;
      source.checkAccess(DateTime.now());
      await dataTemp.rename(data.path);
      // Only this rename publishes the span to future instances.
      await metaTemp.rename(metadata.path);
      if (_quarantined.contains(key)) {
        await _delete(entry);
        return;
      }
      _entries[entry.fileName] = entry;
      final superseded = _entries.values
          .where(
            (old) =>
                old.fileName != entry.fileName &&
                old.key == key &&
                old.etag == entry.etag &&
                old.start >= entry.start &&
                old.end <= entry.end &&
                !_pins.contains(old.fileName),
          )
          .toList();
      for (final old in superseded) {
        _entries.remove(old.fileName);
        await _delete(old);
      }
      await _prune();
    } finally {
      for (final temp in [dataTemp, metaTemp]) {
        try {
          if (await temp.exists()) await temp.delete();
        } catch (_) {}
      }
      if (!await metadata.exists()) {
        try {
          if (await data.exists()) await data.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<void> invalidate(ResourceKey key) async {
    _quarantined.add(key.digest);
    _verifiedHotSpans.removeWhere((_, span) => span.key == key.digest);
    await _init();
    await File(
      '${directory.path}/${key.digest}.invalid',
    ).writeAsString('representation_changed', flush: true);
    for (final entry
        in _entries.values.where((e) => e.key == key.digest).toList()) {
      if (_pins.contains(entry.fileName)) continue;
      _entries.remove(entry.fileName);
      await _delete(entry);
    }
  }

  @override
  Future<void> evict(ResourceKey key) async {
    await _init();
    await _writes;
    _verifiedHotSpans.removeWhere((_, span) => span.key == key.digest);
    for (final entry
        in _entries.values.where((e) => e.key == key.digest).toList()) {
      _entries.remove(entry.fileName);
      await _delete(entry);
    }
  }

  /// Returns an accurate disk usage snapshot, initializing the index if needed.
  Future<SpanCacheStats> stats() async {
    await _init();
    await _writes;
    final distinctKeys = _entries.values.map((e) => e.key).toSet();
    return SpanCacheStats(
      storedBytes: storedBytes,
      maxStorageBytes: maxStorageBytes,
      entryCount: _entries.length,
      maxEntries: maxEntries,
      resourceCount: distinctKeys.length,
      quarantinedCount: _quarantined.length,
    );
  }

  /// Removes all unpinned cached spans (and optionally quarantine markers),
  /// returning the total number of bytes freed.
  Future<int> clear({bool clearQuarantine = false}) async {
    await _init();
    await _writes;
    var freed = 0;
    for (final entry
        in _entries.values.where((e) => !_pins.contains(e.fileName)).toList()) {
      _entries.remove(entry.fileName);
      freed += entry.length;
      await _delete(entry);
    }
    if (clearQuarantine) {
      for (final key in _quarantined.toList()) {
        final marker = File('${directory.path}/$key.invalid');
        try {
          if (await marker.exists()) await marker.delete();
        } catch (_) {}
      }
      _quarantined.clear();
    }
    return freed;
  }

  /// Evicts least-recently-used unpinned spans until total bytes are at or
  /// below [targetBytes], returning the total number of bytes freed.
  Future<int> pruneTo(int targetBytes) async {
    if (targetBytes < 0) {
      throw ArgumentError('targetBytes must be non-negative');
    }
    await _init();
    await _writes;
    var freed = 0;
    final candidates =
        _entries.values.where((e) => !_pins.contains(e.fileName)).toList()
          ..sort((a, b) => a.lastUse.compareTo(b.lastUse));
    for (final entry in candidates) {
      if (storedBytes <= targetBytes) break;
      _entries.remove(entry.fileName);
      freed += entry.length;
      await _delete(entry);
    }
    return freed;
  }

  /// Evicts unpinned spans older than [age], returning bytes freed.
  Future<int> pruneExpired(Duration age, {DateTime? now}) async {
    if (age <= Duration.zero) {
      throw ArgumentError('age must be positive');
    }
    await _init();
    await _writes;
    return _evictOlderThan(age, now: now);
  }

  Future<int> _evictOlderThan(Duration age, {DateTime? now}) async {
    final cutoffMs = (now ?? DateTime.now())
        .subtract(age)
        .millisecondsSinceEpoch;
    var freed = 0;
    final expired = _entries.values
        .where((e) => !_pins.contains(e.fileName) && e.updatedAtMs < cutoffMs)
        .toList();
    for (final entry in expired) {
      _entries.remove(entry.fileName);
      freed += entry.length;
      await _delete(entry);
    }
    return freed;
  }

  Future<void> _prune() async {
    if (maxAge != null) {
      await _evictOlderThan(maxAge!);
    }
    final candidates =
        _entries.values.where((e) => !_pins.contains(e.fileName)).toList()
          ..sort((a, b) => a.lastUse.compareTo(b.lastUse));
    for (final entry in candidates) {
      if (storedBytes <= maxStorageBytes && _entries.length <= maxEntries) {
        break;
      }
      _entries.remove(entry.fileName);
      await _delete(entry);
    }
  }

  Future<Uint8List> _loadVerifiedBytes(
    _Entry entry, {
    required bool highPriority,
  }) async {
    final file = File('${directory.path}/${entry.fileName}');
    final stat = await file.stat();
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        stat.type != FileSystemEntityType.file ||
        stat.size != entry.length) {
      _verifiedHotSpans.remove(entry.fileName);
      throw const FormatException('Cache length mismatch');
    }
    final modifiedMs = stat.modified.millisecondsSinceEpoch;
    final changedMs = stat.changed.millisecondsSinceEpoch;
    if (maxVerifiedHotSpans > 0) {
      final hot = _verifiedHotSpans.remove(entry.fileName);
      if (hot != null &&
          hot.key == entry.key &&
          hot.checksum == entry.checksum &&
          hot.bytes.length == entry.length &&
          hot.modifiedMs == modifiedMs &&
          hot.changedMs == changedMs) {
        _verifiedHotSpans[entry.fileName] = hot;
        _hotSpanHitCount++;
        return hot.bytes;
      }
    }
    final existing = _inflightVerifications[entry.fileName];
    if (existing != null &&
        existing.checksum == entry.checksum &&
        existing.modifiedMs == modifiedMs &&
        existing.changedMs == changedMs) {
      if (highPriority) {
        _SpanHashWorker.instance.promotePath(file.path);
      }
      return existing.future;
    }
    final future = _readAndVerifyFromDisk(
      file,
      entry,
      modifiedMs: modifiedMs,
      changedMs: changedMs,
      highPriority: highPriority,
    );
    final inflight = _InflightVerification(
      checksum: entry.checksum,
      modifiedMs: modifiedMs,
      changedMs: changedMs,
      future: future,
    );
    _inflightVerifications[entry.fileName] = inflight;
    try {
      return await future;
    } finally {
      if (identical(_inflightVerifications[entry.fileName], inflight)) {
        _inflightVerifications.remove(entry.fileName);
      }
    }
  }

  Future<Uint8List> _readAndVerifyFromDisk(
    File file,
    _Entry entry, {
    required int modifiedMs,
    required int changedMs,
    required bool highPriority,
  }) async {
    _diskVerificationCount++;
    final Uint8List bytes;
    final String checksum;
    if (entry.length >= _backgroundHashThreshold) {
      final (transfer, digest) = await _SpanHashWorker.instance.readAndHash(
        file.path,
        highPriority: highPriority,
      );
      bytes = transfer.materialize().asUint8List();
      checksum = digest;
    } else {
      bytes = await file.readAsBytes();
      checksum = sha256.convert(bytes).toString();
    }
    if (bytes.length != entry.length || checksum != entry.checksum) {
      _verifiedHotSpans.remove(entry.fileName);
      throw const FormatException('Cache checksum mismatch');
    }
    if (maxVerifiedHotSpans > 0 &&
        !_quarantined.contains(entry.key) &&
        identical(_entries[entry.fileName], entry)) {
      _verifiedHotSpans.remove(entry.fileName);
      _verifiedHotSpans[entry.fileName] = _VerifiedHotSpan(
        key: entry.key,
        checksum: entry.checksum,
        modifiedMs: modifiedMs,
        changedMs: changedMs,
        bytes: bytes,
      );
      while (_verifiedHotSpans.length > maxVerifiedHotSpans) {
        _verifiedHotSpans.remove(_verifiedHotSpans.keys.first);
      }
    }
    return bytes;
  }

  Future<void> _delete(_Entry entry) async {
    _verifiedHotSpans.remove(entry.fileName);
    for (final file in [
      File(entry.metadataPath),
      File('${directory.path}/${entry.fileName}'),
    ]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }
}

class _VerifiedHotSpan {
  const _VerifiedHotSpan({
    required this.key,
    required this.checksum,
    required this.modifiedMs,
    required this.changedMs,
    required this.bytes,
  });
  final String key;
  final String checksum;
  final int modifiedMs;
  final int changedMs;
  final Uint8List bytes;
}

class _InflightVerification {
  const _InflightVerification({
    required this.checksum,
    required this.modifiedMs,
    required this.changedMs,
    required this.future,
  });
  final String checksum;
  final int modifiedMs;
  final int changedMs;
  final Future<Uint8List> future;
}

class _Entry {
  _Entry({
    required this.key,
    required this.start,
    required this.end,
    required this.total,
    required this.etag,
    required this.mime,
    required this.checksum,
    required this.fileName,
    required this.metadataPath,
    required this.lastUse,
    required this.updatedAtMs,
  }) : lastPersistedAtMs = updatedAtMs;

  factory _Entry.fromJson(
    Map<String, dynamic> data,
    String path,
    int tick,
    int fallbackUpdatedAtMs,
  ) {
    if (data['schema'] != 1) {
      throw const FormatException('Unknown cache schema');
    }
    final rawUpdated = data['updatedAtMs'];
    final entry = _Entry(
      key: data['key'] as String,
      start: data['start'] as int,
      end: data['end'] as int,
      total: data['total'] as int,
      etag: data['etag'] as String?,
      mime: data['mime'] as String,
      checksum: data['checksum'] as String,
      fileName: data['file'] as String,
      metadataPath: path,
      lastUse: tick,
      updatedAtMs: rawUpdated is int ? rawUpdated : fallbackUpdatedAtMs,
    );
    if (entry.start < 0 ||
        entry.end <= entry.start ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(entry.key) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(entry.checksum) ||
        !entry.fileName.startsWith(
          '${entry.key}-${entry.start}-${entry.end}-',
        )) {
      throw const FormatException('Invalid cache metadata');
    }
    return entry;
  }
  final String key;
  final int start;
  final int end;
  final int total;
  final String? etag;
  final String mime;
  final String checksum;
  final String fileName;
  final String metadataPath;
  int lastUse;
  int updatedAtMs;
  int lastPersistedAtMs;
  int get length => end - start;
  Map<String, Object?> toJson() => {
    'schema': 1,
    'key': key,
    'start': start,
    'end': end,
    'total': total,
    'etag': etag,
    'mime': mime,
    'checksum': checksum,
    'file': fileName,
    'updatedAtMs': updatedAtMs,
  };
}

class _SpanHashJob {
  _SpanHashJob({required this.id, required this.op, required this.arg});
  final int id;
  final String op;
  final Object arg;
  final completer = Completer<Object?>();
}

/// Long-lived shared background worker Isolate for SHA-256 hashing and large
/// span file reads, avoiding per-chunk `Isolate.run` thread creation overhead.
/// Dispatches at most one job into the worker at a time and keeps a two-lane
/// priority queue so active playback/seek verifications preempt queued
/// non-active prefetch reads and background commit hashes.
class _SpanHashWorker {
  _SpanHashWorker._();
  static final _SpanHashWorker instance = _SpanHashWorker._();

  Future<SendPort>? _sendPortFuture;
  SendPort? _sendPort;
  final _pending = <int, Completer<Object?>>{};
  final _highQueue = <_SpanHashJob>[];
  final _lowQueue = <_SpanHashJob>[];
  bool _inFlight = false;
  int _nextId = 0;

  Future<SendPort> _ensureWorker() => _sendPortFuture ??= _spawn();

  Future<SendPort> _spawn() async {
    final handshake = ReceivePort();
    final responses = ReceivePort();
    await Isolate.spawn(_workerMain, [handshake.sendPort, responses.sendPort]);
    final sendPort = await handshake.first as SendPort;
    handshake.close();
    _sendPort = sendPort;
    responses.listen((message) {
      if (message is! List || message.length != 3) return;
      final id = message[0] as int;
      _inFlight = false;
      final completer = _pending.remove(id);
      _pump();
      if (completer == null || completer.isCompleted) return;
      final error = message[1];
      if (error != null) {
        completer.completeError(FileSystemException(error.toString()));
      } else {
        completer.complete(message[2]);
      }
    });
    _pump();
    return sendPort;
  }

  void _pump() {
    final port = _sendPort;
    if (port == null || _inFlight) return;
    final job = _highQueue.isNotEmpty
        ? _highQueue.removeAt(0)
        : (_lowQueue.isNotEmpty ? _lowQueue.removeAt(0) : null);
    if (job == null) return;
    _inFlight = true;
    _pending[job.id] = job.completer;
    port.send([job.id, job.op, job.arg]);
  }

  void promotePath(String path) {
    final index = _lowQueue.indexWhere(
      (job) => job.op == 'readAndHash' && job.arg == path,
    );
    if (index >= 0) {
      _highQueue.add(_lowQueue.removeAt(index));
    }
  }

  Future<Object?> _enqueue(
    String op,
    Object arg, {
    required bool highPriority,
  }) async {
    final job = _SpanHashJob(id: ++_nextId, op: op, arg: arg);
    if (highPriority) {
      _highQueue.add(job);
    } else {
      _lowQueue.add(job);
    }
    if (_sendPort != null) {
      _pump();
    } else {
      await _ensureWorker();
      _pump();
    }
    return job.completer.future;
  }

  Future<(TransferableTypedData, String)> readAndHash(
    String path, {
    required bool highPriority,
  }) async {
    final result =
        await _enqueue('readAndHash', path, highPriority: highPriority) as List;
    return (result[0] as TransferableTypedData, result[1] as String);
  }

  Future<String> hashBytes(Uint8List bytes) async {
    final transfer = TransferableTypedData.fromList([bytes]);
    return await _enqueue('hashBytes', transfer, highPriority: false) as String;
  }

  static void _workerMain(List<Object?> init) {
    final handshake = init[0] as SendPort;
    final replyPort = init[1] as SendPort;
    final inbox = ReceivePort();
    handshake.send(inbox.sendPort);
    inbox.listen((message) {
      if (message is! List || message.length != 3) return;
      final id = message[0] as int;
      final op = message[1] as String;
      final arg = message[2];
      try {
        if (op == 'readAndHash') {
          final data = File(arg as String).readAsBytesSync();
          final hash = sha256.convert(data).toString();
          replyPort.send([
            id,
            null,
            [
              TransferableTypedData.fromList([data]),
              hash,
            ],
          ]);
        } else if (op == 'hashBytes') {
          final data = (arg as TransferableTypedData)
              .materialize()
              .asUint8List();
          final hash = sha256.convert(data).toString();
          replyPort.send([id, null, hash]);
        }
      } catch (error) {
        replyPort.send([id, error.toString(), null]);
      }
    });
  }
}

Future<(Map<String, _Entry>, Set<String>)> _scanIndexInBackground(
  String path,
  int maxSpanBytes,
) => Isolate.run(() {
  final directory = Directory(path);
  final entries = <String, _Entry>{};
  final quarantined = <String>{};
  var tick = 0;
  directory.createSync(recursive: true);
  final entities = directory.listSync(followLinks: false);
  for (final entity in entities) {
    if (entity is File &&
        RegExp(r'[a-f0-9]{64}\.invalid$').hasMatch(entity.path)) {
      quarantined.add(
        entity.path.split(Platform.pathSeparator).last.split('.').first,
      );
    }
  }
  final scanned = <_Entry>[];
  for (final entity in entities) {
    if (entity is! File || !entity.path.endsWith('.json')) continue;
    try {
      final metaStat = entity.statSync();
      if (metaStat.size > 16384) continue;
      final data =
          jsonDecode(entity.readAsStringSync()) as Map<String, dynamic>;
      final entry = _Entry.fromJson(
        data,
        entity.path,
        0,
        metaStat.modified.millisecondsSinceEpoch,
      );
      if (entry.length > maxSpanBytes ||
          entry.total < entry.end ||
          !RegExp(
            r'^[a-f0-9]{64}-[0-9]+-[0-9]+-[a-f0-9]{24}\.bin$',
          ).hasMatch(entry.fileName)) {
        continue;
      }
      final file = File('${directory.path}/${entry.fileName}');
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          file.statSync().size != entry.length) {
        continue;
      }
      scanned.add(entry);
    } catch (_) {
      // Uncommitted/corrupt metadata is not a hit.
    }
  }
  scanned.sort((a, b) => a.updatedAtMs.compareTo(b.updatedAtMs));
  for (final entry in scanned) {
    entry.lastUse = ++tick;
    entries[entry.fileName] = entry;
  }
  // A single owner initializes before writing; orphaned managed files came
  // from an interrupted previous transaction and cannot become cache hits.
  for (final entity in entities) {
    if (entity is! File) continue;
    final name = entity.path.split(Platform.pathSeparator).last;
    if (!RegExp(
      r'^[a-f0-9]{64}-[0-9]+-[0-9]+-[a-f0-9]{24}\.(bin|json)(\.tmp|\.(lru\.tmp))?$',
    ).hasMatch(name)) {
      continue;
    }
    if (name.endsWith('.tmp') ||
        (name.endsWith('.bin') && !entries.containsKey(name))) {
      try {
        entity.deleteSync();
      } catch (_) {}
    }
  }
  return (entries, quarantined);
});
