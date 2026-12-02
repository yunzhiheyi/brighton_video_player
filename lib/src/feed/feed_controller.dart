import 'dart:async';
import 'package:flutter/foundation.dart';
import '../engine/feed_preload.dart';
import '../engine/feed_data_preload.dart';
import '../engine/feed_supply_failure.dart';
import 'feed_playback.dart';

class _Cancelled implements Exception {}

/// Subscribe to [cancelled] to cancel the host application's HTTP request.
/// Late results are ignored even if the HTTP client cannot abort its transport.
class BrightonFeedRequest {
  BrightonFeedRequest._(
    this.cursor,
    this.isRefresh, {
    this.isTailCheck = false,
  });
  final Object? cursor;
  final bool isRefresh, isTailCheck;
  final _cancel = Completer<void>();
  bool get isCancelled => _cancel.isCompleted;
  Future<void> get cancelled => _cancel.future;
  void _stop() {
    if (!isCancelled) _cancel.complete();
  }

  Future<T> _wait<T>(Future<T> work) =>
      Future.any([work, cancelled.then<T>((_) => throw _Cancelled())]);
}

class BrightonFeedPage<T> {
  const BrightonFeedPage({
    required this.items,
    required this.hasMore,
    this.nextCursor,
  });
  final List<T> items;
  final bool hasMore;
  final Object? nextCursor;
}

typedef BrightonFeedLoader<T> =
    Future<BrightonFeedPage<T>> Function(BrightonFeedRequest request);

/// Owns metadata requests and playback selection together. Close before opening
/// another native Feed; append never resets the current player or page.
class BrightonFeedController<T> extends ChangeNotifier {
  BrightonFeedController({
    required this.loadPage,
    required this.itemId,
    required this.mediaBuilder,
    required this.playback,
    this.loadAhead = 2,
    this.initialIndex = 0,
    this.requestTimeout = const Duration(seconds: 15),
  }) {
    if (loadAhead < 0 || initialIndex < 0 || requestTimeout <= Duration.zero) {
      throw ArgumentError('Invalid Feed request policy');
    }
    playback.addListener(_changed);
    playback.progress.addListener(_progressed);
    _dataPreload = FeedDataPreload(
      load: playback.prefetchData,
      allowed: () =>
          !_closed &&
          _foreground &&
          !switching &&
          !refreshing &&
          playbackError == null &&
          playback.playingIntent,
    );
    _preload = NativeFeedPreload(
      onReady: _scheduleData,
      warm: (index) async {
        if (!_blockedPreload.contains(itemId(_items[index]))) {
          await playback.warm(mediaBuilder(_items[index]));
        }
      },
      allowed: () =>
          !_closed &&
          _foreground &&
          !switching &&
          !refreshing &&
          playbackError == null &&
          playback.playingIntent,
      ready: () => true,
      readyFor: (index) =>
          _blockedPreload.contains(itemId(_items[index])) ||
          !playback.usesDecodedPreload ||
          playback.isReady(mediaBuilder(_items[index])),
      secondaryFor: (index) {
        final other = _index - (index > _index ? 1 : -1);
        return other >= 0 && other < _items.length ? other : null;
      },
    );
  }
  final BrightonFeedLoader<T> loadPage;
  final String Function(T item) itemId;
  final BrightonFeedMedia Function(T item) mediaBuilder;
  final BrightonFeedPlayback playback;
  final int loadAhead, initialIndex;
  bool _firstPage = true;
  final Duration requestTimeout;
  late final NativeFeedPreload _preload;
  late final FeedDataPreload _dataPreload;
  List<T> _items = const [];
  final _blockedPreload = <String>{};
  List<T> get items => _items;
  int _index = 0,
      _direction = 1,
      _selection = 0,
      _dataEpoch = 0,
      _interaction = 0;
  int get interactionRevision => _interaction;
  bool get canSeek =>
      !_closed && !_resetting && !refreshing && !switching && _foreground;
  int get index => _index;
  T? get currentItem => _items.isEmpty ? null : _items[_index];
  bool refreshing = false,
      loadingMore = false,
      hasMore = true,
      switching = false;
  bool tailChecked = false;
  bool get checkingTail => loadingMore && _request?.isTailCheck == true;
  bool get closed => _closed;
  Object? refreshError, pageError, playbackError;
  int navigationRevision = 0, selectedRecoveryAttempts = 0;
  Object? _cursor;
  bool _closed = false,
      _disposed = false,
      _started = false,
      _foreground = true,
      _resetting = false;
  BrightonFeedRequest? _request;
  Future<void>? _refreshFuture, _moreFuture, _closeFuture;
  String? _progressItem;
  bool _dataBuffering = false;
  Duration _dataPosition = Duration.zero;
  int _stalledSamples = 0;
  Duration _lastPreloadPulse = Duration.zero;
  void _progressed() {
    final progress = playback.progress.value;
    if (_closed ||
        !_foreground ||
        currentItem == null ||
        progress.itemId != itemId(currentItem as T)) {
      return;
    }
    if (progress.error != null) {
      playbackError = progress.error;
      _blockedPreload.add(progress.itemId!);
      _preload.cancel();
      _dataPreload.cancel(newSelection: false);
      _changed();
      return;
    }
    // AVPlayer can report "not likely to keep up" while its clock advances.
    // Use actual queried progress to avoid cancelling useful byte work then.
    final advancing =
        progress.itemId != _progressItem || progress.position != _dataPosition;
    _dataPosition = progress.position;
    _stalledSamples = progress.buffering && !advancing
        ? _stalledSamples + 1
        : 0;
    if (_stalledSamples >= 2) {
      if (!_dataBuffering) _dataPreload.cancel(newSelection: false);
      _dataBuffering = true;
      return;
    }
    _dataBuffering = false;
    if (_progressItem != progress.itemId ||
        progress.position < _lastPreloadPulse) {
      _progressItem = progress.itemId;
      _lastPreloadPulse = progress.position;
      _scheduleData();
      return;
    }
    if (refreshing ||
        switching ||
        !playback.playingIntent ||
        !playback.usesDecodedPreload) {
      return;
    }
    _scheduleData();
    if (progress.position - _lastPreloadPulse < const Duration(seconds: 2)) {
      return;
    }
    _lastPreloadPulse = progress.position;
    for (final index in [_index - 1, _index + 1]) {
      if (index >= 0 &&
          index < _items.length &&
          !_blockedPreload.contains(itemId(_items[index])) &&
          playback.waitsForCurrentBuffer(mediaBuilder(_items[index]))) {
        _preload.resumeDeferred();
        break;
      }
    }
  }

  Iterable<BrightonFeedMedia> _aheadMedia({int start = 2}) sync* {
    for (var distance = start; distance <= 4; distance++) {
      final index = _index + _direction * distance;
      if (index < 0 || index >= _items.length) continue;
      BrightonFeedMedia media;
      try {
        media = mediaBuilder(_items[index]);
      } catch (_) {
        continue;
      }
      yield media;
    }
  }

  void _scheduleData() {
    if (_items.isEmpty || !playback.usesDecodedPreload) return;
    _dataPreload.schedule(_aheadMedia());
  }

  void _changed() {
    if (!playback.playingIntent || !playback.usesDecodedPreload) {
      _dataPreload.cancel(newSelection: false);
    }
    if (!_disposed && !_closed) notifyListeners();
  }

  Future<void> initialize() {
    if (_started) return _refreshFuture ?? Future.value();
    _started = true;
    return refresh();
  }

  List<T> _unique(Iterable<T> values, {Set<String>? seen}) {
    final keys = seen ?? <String>{};
    return [
      for (final item in values)
        if (keys.add(itemId(item))) item,
    ];
  }

  Future<void> refresh() {
    if (_closed) return Future.value();
    if (refreshing) return _refreshFuture!;
    _started = true;
    final epoch = ++_dataEpoch;
    ++_interaction;
    _request?._stop();
    final request = _request = BrightonFeedRequest._(null, true);
    refreshing = true;
    loadingMore = false;
    refreshError = null;
    pageError = null;
    tailChecked = false;
    final done = Completer<void>();
    _refreshFuture = done.future;
    _preload.cancel();
    _dataPreload.cancel(reset: true);
    _changed();
    _refresh(request, epoch).then(done.complete, onError: done.completeError);
    return done.future;
  }

  bool _valid(BrightonFeedRequest request, int epoch) =>
      !_closed && epoch == _dataEpoch && !request.isCancelled;
  Future<void> _refresh(BrightonFeedRequest request, int epoch) async {
    try {
      final page = await request
          ._wait(Future.sync(() => loadPage(request)))
          .timeout(requestTimeout);
      if (!_valid(request, epoch)) return;
      final next = _unique(page.items);
      ++_selection;
      _blockedPreload.clear();
      _items = List<T>.unmodifiable(next);
      _index = _firstPage && next.isNotEmpty
          ? initialIndex.clamp(0, next.length - 1)
          : 0;
      _firstPage = false;
      _cursor = page.nextCursor;
      hasMore = page.hasMore;
      ++navigationRevision;
      playbackError = null;
      switching = false;
      _resetting = true;
      _preload.cancel();
      _changed();
      try {
        await playback.reset();
      } catch (error) {
        if (_valid(request, epoch)) playbackError = error;
      }
      if (!_valid(request, epoch)) return;
      _resetting = false;
      if (playbackError == null && _items.isNotEmpty) {
        unawaited(select(_index, force: true));
      }
    } on _Cancelled {
      // A replacement refresh owns the next list.
    } catch (error) {
      if (_valid(request, epoch)) refreshError = error;
      if (error is TimeoutException) request._stop();
    } finally {
      if (identical(_request, request)) _request = null;
      if (epoch == _dataEpoch && !_closed) {
        refreshing = false;
        _resetting = false;
        _changed();
        if (_items.isNotEmpty && _items.length - _index - 1 <= loadAhead) {
          unawaited(loadMore());
        }
      }
    }
  }

  Future<void> loadMore({bool retry = false}) => _loadMore(retry: retry);

  /// A deliberate upward pull on the last page may check for new server items
  /// even after hasMore=false. Automatic threshold paging still respects it.
  Future<void> checkTail() {
    if (_items.isEmpty || _index != _items.length - 1 || !_foreground) {
      return Future.value();
    }
    return _loadMore(retry: true, tailCheck: true);
  }

  Future<void> _loadMore({bool retry = false, bool tailCheck = false}) {
    if (_items.isEmpty) return initialize();
    if (_closed ||
        refreshing ||
        (!hasMore && !tailCheck) ||
        (pageError != null && !retry)) {
      return Future.value();
    }
    if (_moreFuture != null && loadingMore) return _moreFuture!;
    final epoch = _dataEpoch;
    final request = _request = BrightonFeedRequest._(
      _cursor,
      false,
      isTailCheck: tailCheck,
    );
    final done = Completer<void>();
    _moreFuture = done.future;
    loadingMore = true;
    pageError = null;
    _changed();
    _append(request, epoch).then(done.complete, onError: done.completeError);
    return done.future;
  }

  Future<void> _append(BrightonFeedRequest request, int epoch) async {
    try {
      final page = await request
          ._wait(Future.sync(() => loadPage(request)))
          .timeout(requestTimeout);
      if (!_valid(request, epoch)) return;
      final added = _unique(page.items, seen: _items.map(itemId).toSet());
      if (added.isEmpty && page.hasMore) {
        throw StateError('Page contained no new items');
      }
      _items = List<T>.unmodifiable(_items.followedBy(added));
      _cursor = page.nextCursor ?? _cursor;
      hasMore = page.hasMore;
      tailChecked = request.isTailCheck && added.isEmpty;
      _scheduleNeighbours();
    } on _Cancelled {
      // A refresh/close invalidates this page and its errors.
    } catch (error) {
      if (_valid(request, epoch)) pageError = error;
      if (error is TimeoutException) request._stop();
    } finally {
      if (identical(_request, request) && !_closed) {
        _request = null;
        loadingMore = false;
        _moreFuture = null;
        _changed();
      }
    }
  }

  void direction(int value) {
    final next = value >= 0 ? 1 : -1;
    if (next != _direction) {
      _dataPreload.cancel(reset: true, newSelection: false);
    }
    _direction = next;
    _scheduleNeighbours();
  }

  void _scheduleNeighbours() {
    if (_items.isEmpty || switching || _closed || !_foreground) return;
    final next = _nextNeighbour();
    if (next != null) _preload.predict(next);
  }

  int? _nextNeighbour() {
    for (final direction in [_direction, -_direction]) {
      final next = _index + direction;
      if (next >= 0 && next < _items.length) return next;
    }
    return null;
  }

  Future<void> select(int index, {bool force = false}) async {
    if (_closed || !_foreground || index < 0 || index >= _items.length) return;
    final id = itemId(_items[index]);
    if (!force &&
        _index == index &&
        (switching || (playback.activeItemId == id && playbackError == null))) {
      return;
    }
    if (index != _index) _direction = index > _index ? 1 : -1;
    _index = index;
    _blockedPreload.remove(id); // Explicit selection permits another attempt.
    ++_interaction;
    final selection = ++_selection;
    selectedRecoveryAttempts = 0;
    _preload.beginSelection(selection);
    if (_resetting) {
      _changed();
      return;
    }
    switching = true;
    playbackError = null;
    _changed();
    if (_items.length - index - 1 <= loadAhead) unawaited(loadMore());
    final timeout = playback.selectionTimeout;
    final selectionClock = Stopwatch()..start();
    Duration? remaining() =>
        timeout == null ? null : timeout - selectionClock.elapsed;
    try {
      final selectedMedia = mediaBuilder(_items[index]);
      _dataPreload.cancel(keep: selectedMedia);
      var committed = false;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final left = remaining();
          if (left != null && left <= Duration.zero) {
            throw const FeedSupplyFailure();
          }
          committed = left == null
              ? await playback.select(id, selectedMedia)
              : await playback.selectWithin(id, selectedMedia, left);
          break;
        } on FeedSupplyFailure {
          if (_selected(selection)) _blockedPreload.add(id);
          final left = remaining();
          // A failed item must not immediately return as the opposite neighbour
          // of the next selection and restart its obsolete network work.
          if (attempt != 0 ||
              !_selected(selection) ||
              !playback.playingIntent ||
              (left != null && left <= const Duration(milliseconds: 250))) {
            rethrow;
          }
          selectedRecoveryAttempts = 1;
          _changed();
          await Future<void>.delayed(const Duration(milliseconds: 250));
          if (!_selected(selection) || !playback.playingIntent) return;
        }
      }
      if (!_selected(selection)) return;
      if (!committed) throw StateError('Feed handoff did not commit');
    } catch (error) {
      if (_selected(selection)) {
        _dataPreload.cancel(newSelection: false);
        playbackError = error;
        _blockedPreload.add(id);
      }
    } finally {
      if (_selected(selection)) {
        switching = false;
        if (playbackError == null) _scheduleData();
        final next = _nextNeighbour();
        _preload.selectionSettled(
          selection,
          next: playbackError == null ? next : null,
        );
        _changed();
      }
    }
  }

  bool _selected(int revision) =>
      !_closed && _foreground && revision == _selection;
  Future<void> setPlaying(bool playing) async {
    ++_selection;
    ++_interaction;
    switching = false;
    _preload.cancel();
    _dataPreload.cancel();
    await playback.setPlaying(playing);
    _changed();
    if (playing &&
        currentItem != null &&
        (playback.activeItemId != itemId(currentItem as T) ||
            playbackError != null ||
            (playback.progress.value.itemId == itemId(currentItem as T) &&
                playback.progress.value.error != null))) {
      // An interrupted retry can leave the failed instance as the active ID.
      // Resuming that ID must reopen it instead of granting it playback again.
      await select(_index, force: true);
    } else if (playing) {
      _scheduleNeighbours();
    }
  }

  Future<bool> seek(Duration target) async {
    if (!canSeek || currentItem == null) return false;
    final interaction = _interaction;
    _preload.cancel();
    _dataPreload.cancel(newSelection: false);
    try {
      return await playback.seek(target);
    } catch (error) {
      if (!_closed && interaction == _interaction) {
        playbackError = error;
        _changed();
      }
      return false;
    } finally {
      if (!_closed && interaction == _interaction) _scheduleNeighbours();
    }
  }

  Future<void> suspend() async {
    _foreground = false;
    ++_selection;
    ++_interaction;
    switching = false;
    _preload.cancel();
    _dataPreload.cancel();
    await playback.suspend();
    _changed();
  }

  Future<void> foreground() async {
    if (_closed) return;
    _foreground = true;
    await playback.foreground();
    _changed();
  }

  Map<String, Object?> get diagnostics => {
    ...playback.diagnostics,
    'selectedRecoveryAttempts': selectedRecoveryAttempts,
    'dataPreload': _dataPreload.diagnostics,
    'feedData': {
      'items': _items.length,
      'index': _index,
      'hasMore': hasMore,
      'refreshing': refreshing,
      'loadingMore': loadingMore,
      'pageFailed': pageError != null,
    },
  };
  Future<void> close() => _closeFuture ??= _close();
  Future<void> _close() async {
    _closed = true;
    ++_selection;
    ++_interaction;
    ++_dataEpoch;
    _request?._stop();
    _preload.dispose();
    playback.removeListener(_changed);
    playback.progress.removeListener(_progressed);
    if (!_disposed) notifyListeners();
    final dataClosed = _dataPreload.close();
    try {
      await playback.suspend();
      await dataClosed;
    } finally {
      await playback.close();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    close().ignore();
    playback.dispose();
    super.dispose();
  }
}
