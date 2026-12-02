import 'dart:async';

/// Internal scheduling contract shared by the optional native Feed adapters.
enum FeedWorkKind { selection, prediction }

class FeedWorkCancelled implements Exception {
  const FeedWorkCancelled();
}

/// Cancels waits, not resource ownership. The adapter must still await disposal.
class FeedWorkToken {
  final _cancelled = Completer<void>();
  final _clock = Stopwatch()..start();
  int? _cancelledAt;
  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get cancelled => _cancelled.future;
  int? get cancellationAgeMs =>
      _cancelledAt == null ? null : _clock.elapsedMilliseconds - _cancelledAt!;

  void check() {
    if (isCancelled) throw const FeedWorkCancelled();
  }

  Future<T> wait<T>(Future<T> pending) {
    // Attach an error owner even when cancellation preceded this call.
    if (isCancelled) {
      pending.ignore();
      return Future.error(const FeedWorkCancelled());
    }
    return Future.any([
      pending,
      _cancelled.future.then<T>((_) => throw const FeedWorkCancelled()),
    ]);
  }

  void _cancel() {
    if (isCancelled) return;
    _cancelledAt = _clock.elapsedMilliseconds;
    _cancelled.complete();
  }
}

abstract class _FeedWork {
  _FeedWork(this.kind);
  final FeedWorkKind kind;
  final token = FeedWorkToken();
  bool get isSettled;
  Future<void> run();
  void skip();
  void fail(Object error, StackTrace stack);
}

class _Request<T> extends _FeedWork {
  _Request(super.kind, this.action, this.onSkipped);
  final Future<T> Function(FeedWorkToken) action;
  final T Function() onSkipped;
  final result = Completer<T>();
  @override
  bool get isSettled => result.isCompleted;

  @override
  Future<void> run() async {
    try {
      token.check();
      result.complete(await action(token));
    } on FeedWorkCancelled {
      skip();
    } catch (error, stack) {
      fail(error, stack);
    }
  }

  @override
  void skip() {
    token._cancel();
    if (!result.isCompleted) result.complete(onSkipped());
  }

  @override
  void fail(Object error, StackTrace stack) {
    if (!result.isCompleted) result.completeError(error, stack);
  }
}

/// One running request and one replaceable pending request, on the adapter's
/// existing release/control queue. A newer request cancels the running wait;
/// its cleanup still completes before the next request can acquire a slot.
class FeedWorkQueue {
  FeedWorkQueue({required this.enqueue});
  final Future<void> Function(Future<void> Function()) enqueue;
  _FeedWork? _active, _pending;
  bool _scheduled = false;
  int _turn = 0;

  int get pendingCount => _pending == null ? 0 : 1;
  bool get hasSelection => [_active, _pending].any(
    (work) =>
        work?.kind == FeedWorkKind.selection &&
        !work!.token.isCancelled &&
        !work.isSettled,
  );

  Future<T> submit<T>(
    FeedWorkKind kind,
    Future<T> Function(FeedWorkToken) action, {
    required T Function() onSkipped,
  }) {
    final request = _Request(kind, action, onSkipped);
    request.result.future.ignore();
    if (kind == FeedWorkKind.prediction && hasSelection) {
      request.skip();
      return request.result.future;
    }
    _active?.token._cancel();
    _pending?.skip();
    _pending = request;
    _schedule();
    return request.result.future;
  }

  void cancel() {
    _active?.token._cancel();
    _pending?.skip();
    _pending = null;
    if (_active == null && _scheduled) {
      // A queued drain must not adopt a later selection ahead of a control
      // appended after cancellation. Retire its queue position as a no-op.
      ++_turn;
      _scheduled = false;
    }
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    final turn = ++_turn;
    enqueue(() async {
      if (turn != _turn) return;
      final request = _pending;
      _pending = null;
      _active = request;
      try {
        await request?.run();
      } finally {
        if (turn == _turn) {
          _active = null;
          _scheduled = false;
          // Append behind any controls already queued during cancellation.
          if (_pending != null) _schedule();
        }
      }
    }).then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        if (turn != _turn) return;
        _scheduled = false;
        _pending?.fail(error, stack);
        _pending = null;
      },
    );
  }
}
