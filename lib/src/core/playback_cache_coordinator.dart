import 'dart:async';

import 'package:flutter/foundation.dart';

import '../cache_adapter.dart';

enum BrightonVideoCacheState {
  unknown,
  checking,
  notCached,
  partialCached,
  fullCached,
  error,
}

/// Manages cache status probing, debounced background downloading, and cache
/// invalidation/cancellation for a single [BrightonVideoController] source.
class BrightonPlaybackCacheCoordinator {
  BrightonPlaybackCacheCoordinator({
    required this.cacheAdapter,
    required this.sourceUrl,
    required this.headers,
    required this.isLocalSource,
    required this.backgroundCacheDelay,
    required this.isDisposed,
    required this.onChanged,
  });

  final VideoCacheAdapter cacheAdapter;
  final String sourceUrl;
  final Map<String, String> headers;
  final bool isLocalSource;
  final Duration backgroundCacheDelay;
  final bool Function() isDisposed;
  final VoidCallback onChanged;

  int _cacheGeneration = 0;
  Future<void>? _cacheRefreshFuture;
  Future<void>? _backgroundDownloadFuture;
  Timer? _backgroundCacheTimer;

  BrightonVideoCacheState _state = BrightonVideoCacheState.unknown;
  String? _rawError;

  BrightonVideoCacheState get state => _state;
  String? get rawError => _rawError;

  String get stateText => switch (_state) {
    BrightonVideoCacheState.unknown => 'UNKNOWN',
    BrightonVideoCacheState.checking => 'CHECKING',
    BrightonVideoCacheState.notCached => 'NOT_CACHED',
    BrightonVideoCacheState.partialCached => 'PARTIAL_CACHED',
    BrightonVideoCacheState.fullCached => 'FULL_CACHED',
    BrightonVideoCacheState.error => 'CACHE_ERROR',
  };

  void cancelScheduledBackgroundDownload() {
    _backgroundCacheTimer?.cancel();
    _backgroundCacheTimer = null;
  }

  void scheduleBackgroundDownload(bool Function() isStillActive) {
    cancelScheduledBackgroundDownload();
    _backgroundCacheTimer = Timer(backgroundCacheDelay, () {
      if (isStillActive()) {
        unawaited(_startBackgroundDownloadSafely());
      }
    });
  }

  Future<void> preCache({bool downloadNow = true}) async {
    if (isDisposed() || isLocalSource) return;
    await cacheAdapter.preCache(
      sourceUrl,
      headers: headers,
      downloadNow: downloadNow,
    );
    if (!isDisposed()) await refreshCacheState();
  }

  Future<void> _startBackgroundDownloadSafely() async {
    final generation = _cacheGeneration;
    try {
      await downloadInBackground();
    } catch (error) {
      if (isDisposed() || generation != _cacheGeneration) return;
      _state = BrightonVideoCacheState.error;
      _rawError = error.toString();
      onChanged();
    }
  }

  Future<void> downloadInBackground() {
    if (isDisposed() || isLocalSource) return Future.value();
    final pending = _backgroundDownloadFuture;
    if (pending != null) return pending;
    late final Future<void> task;
    task = _downloadInBackground(_cacheGeneration).whenComplete(() {
      if (identical(_backgroundDownloadFuture, task)) {
        _backgroundDownloadFuture = null;
      }
    });
    _backgroundDownloadFuture = task;
    return task;
  }

  Future<void> _downloadInBackground(int generation) async {
    if (await isCached(checkFull: true)) {
      if (isDisposed() || generation != _cacheGeneration) return;
      _state = BrightonVideoCacheState.fullCached;
      _rawError = null;
      onChanged();
      return;
    }
    if (isDisposed() || generation != _cacheGeneration) return;
    final partial = await isCached();
    if (isDisposed() || generation != _cacheGeneration) return;
    if (partial) {
      _state = BrightonVideoCacheState.partialCached;
      _rawError = null;
      onChanged();
    }
    await cacheAdapter.downloadInBackground(sourceUrl, headers: headers);
    if (!isDisposed() && generation == _cacheGeneration) {
      await refreshCacheState();
    }
  }

  Future<bool> isCached({bool checkFull = false}) {
    if (isDisposed() || isLocalSource) return Future.value(false);
    return cacheAdapter
        .isCached(sourceUrl, headers: headers, checkFull: checkFull)
        .timeout(const Duration(seconds: 3));
  }

  Future<void> refreshCacheState() {
    if (isDisposed() || isLocalSource) return Future.value();
    final pending = _cacheRefreshFuture;
    if (pending != null) return pending;
    late final Future<void> task;
    task = _refreshCacheState(_cacheGeneration).whenComplete(() {
      if (identical(_cacheRefreshFuture, task)) _cacheRefreshFuture = null;
    });
    _cacheRefreshFuture = task;
    return task;
  }

  Future<void> _refreshCacheState(int generation) async {
    await Future<void>.value();
    if (isDisposed() || generation != _cacheGeneration) return;
    _state = BrightonVideoCacheState.checking;
    _rawError = null;
    onChanged();
    try {
      final full = await isCached(checkFull: true);
      if (isDisposed() || generation != _cacheGeneration) return;
      final partial = !full && await isCached();
      if (isDisposed() || generation != _cacheGeneration) return;
      _state = full
          ? BrightonVideoCacheState.fullCached
          : partial
          ? BrightonVideoCacheState.partialCached
          : BrightonVideoCacheState.notCached;
    } catch (error) {
      if (isDisposed() || generation != _cacheGeneration) return;
      _state = BrightonVideoCacheState.error;
      _rawError = error.toString();
    }
    onChanged();
  }

  Future<void> removeCache({bool singleFile = false}) async {
    if (isDisposed() || isLocalSource) return;
    cancelScheduledBackgroundDownload();
    ++_cacheGeneration;
    _cacheRefreshFuture = null;
    await cancelBackgroundDownload();
    if (isDisposed()) return;
    await cacheAdapter.removeCache(sourceUrl, singleFile: singleFile);
    if (!isDisposed()) await refreshCacheState();
  }

  Future<void> cancelBackgroundDownload() async {
    if (isDisposed() || isLocalSource) return;
    cancelScheduledBackgroundDownload();
    ++_cacheGeneration;
    _backgroundDownloadFuture = null;
    _cacheRefreshFuture = null;
    final adapter = cacheAdapter;
    if (adapter is VideoCacheDownloadControl) {
      await (adapter as VideoCacheDownloadControl).cancelDownloads(sourceUrl);
    }
  }

  void dispose() {
    ++_cacheGeneration;
    cancelScheduledBackgroundDownload();
  }
}
