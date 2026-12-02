import 'dart:async';

/// A prediction must never interrupt an unfinished selected-video activation.
/// Retries are bounded and only run while the page still permits preloading.
class NativeFeedPreload {
  NativeFeedPreload({
    required this.warm,
    required this.allowed,
    required this.ready,
    this.secondaryFor,
    this.readyFor,
    this.onReady,
  });

  final Future<void> Function(int index) warm;
  final bool Function() allowed;
  final bool Function() ready;
  final int? Function(int primary)? secondaryFor;
  final bool Function(int index)? readyFor;
  final void Function()? onReady;
  Timer? _timer;
  int _revision = 0;
  int? _selection;
  int? _prediction;
  bool _disposed = false, _exhausted = false;

  void beginSelection(int request) {
    cancel();
    _selection = request;
  }

  void selectionSettled(int request, {int? next}) {
    if (_selection != request || _disposed) return;
    _selection = null;
    if (next != null) predict(next);
  }

  void predict(int index) {
    // Repeated updates during the same drag must not postpone useful work
    // indefinitely, or restart an exhausted retry budget on every frame.
    // Check before cancel(), which also clears a cancelled selection's gate.
    if (_disposed || _selection != null || _prediction == index) return;
    cancel();
    _prediction = index;
    _schedule(index, _revision, 0);
  }

  void _schedule(int index, int revision, int attempt) {
    _timer = Timer(Duration(milliseconds: attempt == 0 ? 120 : 500), () async {
      if (!_valid(revision)) return;
      int? secondary;
      try {
        await warm(index);
        if (_valid(revision)) {
          secondary = secondaryFor?.call(index);
          if (secondary != null && secondary != index) await warm(secondary);
        }
      } catch (_) {
        // Preparation failures stay in the native session's diagnostics.
      }
      if (_valid(revision) &&
          (readyFor?.call(index) ?? ready()) &&
          (secondary == null || (readyFor?.call(secondary) ?? ready()))) {
        onReady?.call();
      }
      if (_valid(revision) &&
          (!(readyFor?.call(index) ?? ready()) ||
              (secondary != null && !(readyFor?.call(secondary) ?? ready())))) {
        if (attempt < 2) {
          _schedule(index, revision, attempt + 1);
        } else {
          _exhausted = true;
        }
      }
    });
  }

  bool _valid(int revision) =>
      !_disposed && revision == _revision && _selection == null && allowed();

  /// Resume only when the host has new evidence that current-buffer deferral
  /// can be revisited. Transport/identity failures must not use this signal.
  void resumeDeferred() {
    final index = _prediction;
    if (!_exhausted || index == null || !allowed()) return;
    cancel();
    predict(index);
  }

  void cancel() {
    ++_revision;
    _selection = null;
    _prediction = null;
    _exhausted = false;
    _timer?.cancel();
    _timer = null;
  }

  void dispose() {
    _disposed = true;
    cancel();
  }
}
