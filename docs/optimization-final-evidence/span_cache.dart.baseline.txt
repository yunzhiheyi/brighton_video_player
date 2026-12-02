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

abstract class SpanCache {
  Future<CachedRange?> read(MediaSource source, ByteRange range);
  Future<void> commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  );
  Future<void> invalidate(ResourceKey key);
}

abstract class RemovableSpanCache {
  /// Eviction is distinct from representation quarantine. It does not authorize
  /// reuse of a quarantined content version.
  Future<void> evict(ResourceKey key);
}

/// Bounded, atomic spans. One owner per directory; no cross-process writer pool.
/// The metadata rename is the commit marker; temporary/partial files are misses.
class FileSpanCache implements SpanCache, RemovableSpanCache {
  FileSpanCache(
    Directory root, {
    this.maxStorageBytes = 512 * 1024 * 1024,
    this.maxSpanBytes = 1024 * 1024,
    this.maxEntries = 1024,
  }) : directory = Directory('${root.path}/brighton-spans-v1') {
    if (maxStorageBytes <= 0 || maxSpanBytes <= 0 || maxEntries <= 0) {
      throw ArgumentError('Cache budgets must be positive');
    }
  }
  static const _backgroundHashThreshold = 64 * 1024;
  final Directory directory;
  final int maxStorageBytes;
  final int maxSpanBytes;
  final int maxEntries;
  final _entries = <String, _Entry>{};
  final _quarantined = <String>{};
  final _pins = <String>{};
  final _random = Random.secure();
  Future<void>? _ready;
  Future<void> _writes = Future.value();
  int _tick = 0;
  int get storedBytes =>
      _entries.values.fold(0, (sum, entry) => sum + entry.length);
  int get entryCount => _entries.length;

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

  @override
  Future<CachedRange?> read(MediaSource source, ByteRange requested) async {
    source.checkAccess(DateTime.now());
    if (!source.mayPersist || _quarantined.contains(source.key.digest)) {
      return null;
    }
    await _init();
    final key = source.key.digest;
    if (_quarantined.contains(key)) return null;
    final candidates =
        _entries.values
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
    for (final entry in candidates) {
      _pins.add(entry.fileName);
      try {
        final file = File('${directory.path}/${entry.fileName}');
        final stat = await file.stat();
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.file ||
            stat.type != FileSystemEntityType.file ||
            stat.size != entry.length) {
          throw const FormatException('Cache length mismatch');
        }
        final Uint8List bytes;
        final String checksum;
        if (entry.length >= _backgroundHashThreshold) {
          final (transfer, digest) = await _readAndHashInBackground(file.path);
          bytes = transfer.materialize().asUint8List();
          checksum = digest;
        } else {
          bytes = await file.readAsBytes();
          checksum = sha256.convert(bytes).toString();
        }
        if (bytes.length != entry.length || checksum != entry.checksum) {
          throw const FormatException('Cache checksum mismatch');
        }
        if (_quarantined.contains(key)) return null;
        source.checkAccess(DateTime.now());
        entry.lastUse = ++_tick;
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
    return null;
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
        checksum = await _hashInBackground(bytes);
      } else {
        checksum = sha256.convert(bytes).toString();
      }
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
    for (final entry
        in _entries.values.where((e) => e.key == key.digest).toList()) {
      _entries.remove(entry.fileName);
      await _delete(entry);
    }
  }

  Future<void> _prune() async {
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

  Future<void> _delete(_Entry entry) async {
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
  });
  factory _Entry.fromJson(Map<String, dynamic> data, String path, int tick) {
    if (data['schema'] != 1) {
      throw const FormatException('Unknown cache schema');
    }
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
  };
}

Future<(TransferableTypedData, String)> _readAndHashInBackground(String path) =>
    Isolate.run(() async {
      final data = await File(path).readAsBytes();
      final hash = sha256.convert(data).toString();
      return (TransferableTypedData.fromList([data]), hash);
    });

Future<String> _hashInBackground(Uint8List bytes) {
  final transfer = TransferableTypedData.fromList([bytes]);
  return Isolate.run(() {
    final data = transfer.materialize().asUint8List();
    return sha256.convert(data).toString();
  });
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
  for (final entity in entities) {
    if (entity is! File || !entity.path.endsWith('.json')) continue;
    try {
      if (entity.statSync().size > 16384) continue;
      final data =
          jsonDecode(entity.readAsStringSync()) as Map<String, dynamic>;
      final entry = _Entry.fromJson(data, entity.path, ++tick);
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
      entries[entry.fileName] = entry;
    } catch (_) {
      // Uncommitted/corrupt metadata is not a hit.
    }
  }
  // A single owner initializes before writing; orphaned managed files came
  // from an interrupted previous transaction and cannot become cache hits.
  for (final entity in entities) {
    if (entity is! File) continue;
    final name = entity.path.split(Platform.pathSeparator).last;
    if (!RegExp(
      r'^[a-f0-9]{64}-[0-9]+-[0-9]+-[a-f0-9]{24}\.(bin|json)(\.tmp)?$',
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
