/// These events describe controller operations, not decoded or visible frames.
enum BrightonPlaybackEventType {
  initializationStarted,
  routeSelected,
  nativeReady,
  fallbackStarted,
  seekRequested,
  seekCompleted,
  positionRestored,
  playbackProgressObserved,
  failed,
  disposed,
}

enum BrightonPlaybackRoute { direct, proxy }

/// Monotonic time since controller creation. No URL, token or headers are stored.
class BrightonPlaybackEvent {
  const BrightonPlaybackEvent({
    required this.type,
    required this.elapsed,
    required this.generation,
    this.route,
    this.operationId,
    this.position,
  });

  final BrightonPlaybackEventType type;
  final Duration elapsed;
  final int generation;
  final BrightonPlaybackRoute? route;
  final int? operationId;
  final Duration? position;
}
