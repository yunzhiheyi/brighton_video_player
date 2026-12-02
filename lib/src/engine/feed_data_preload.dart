import 'dart:async';
import '../feed/feed_playback.dart';
import 'feed_work_queue.dart';

/// One cancellable byte worker, separate from the three decoder slots.
class FeedDataPreload {
  FeedDataPreload({required this.load, required this.allowed});
  final Future<bool> Function(BrightonFeedMedia, Future<void>) load;
  final bool Function() allowed;
  Future<void> _serial = Future.value();
  late final _queue = FeedWorkQueue(
    enqueue: (action) {
      final next = _serial.then((_) => action());
      _serial = next.catchError((Object _) {});
      return next;
    },
  );
  final _done = <(String, String?, int)>{};
  final _attempted = <(String, String?, int)>{};
  bool _busy = false, _closed = false;
  int _revision = 0;
  (String, String?, int)? _current;
  (String, String?, int) _key(BrightonFeedMedia media) =>
      (media.source.key.digest, media.source.expectedETag, media.contentLength);

  void cancel({
    bool reset = false,
    bool newSelection = true,
    BrightonFeedMedia? keep,
  }) {
    ++_revision;
    // A head that now belongs to the selected video is useful work. Let that
    // transfer finish, then drop the rest of the obsolete window.
    final useful = keep != null && _current == _key(keep);
    if (!useful) _queue.cancel();
    if (newSelection) _attempted.clear();
    if (reset) _done.clear();
  }

  void schedule(Iterable<BrightonFeedMedia> sources) {
    if (_closed || _busy || !allowed()) return;
    final pending = sources
        .where((m) => !_done.contains(_key(m)) && !_attempted.contains(_key(m)))
        .take(3)
        .toList();
    if (pending.isEmpty) return;
    _busy = true;
    final revision = _revision;
    unawaited(
      _queue
          .submit<void>(FeedWorkKind.prediction, (work) async {
            for (final media in pending) {
              work.check();
              if (revision != _revision || !allowed()) return;
              _current = _key(media);
              try {
                final loaded = await load(media, work.cancelled);
                work.check();
                // Buffer gate: revisit after real playback progress.
                if (!loaded) {
                  return;
                }
                _done.add(_key(media));
                if (_done.length > 32) _done.remove(_done.first);
              } on FeedWorkCancelled {
                rethrow;
              } catch (_) {
                work.check();
                _attempted.add(_key(media));
              }
            }
          }, onSkipped: () {})
          .whenComplete(() {
            _busy = false;
            _current = null;
          }),
    );
  }

  Map<String, Object?> get diagnostics => {
    'busy': _busy,
    'maxHeadsPerWindow': 3,
    'completed': [for (final key in _done) key.$1],
    'failed': [for (final key in _attempted) key.$1],
  };

  Future<void> close() async {
    _closed = true;
    _queue.cancel();
    await _serial;
  }
}
