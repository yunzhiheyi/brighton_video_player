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

/// Privacy-safe classification of why a proxy playback attempt fell back to
/// direct origin playback. Never contains URLs, localhost tokens, or headers.
enum BrightonFallbackReason {
  proxyResolveTimeout,
  proxyResolveError,
  proxyInitTimeout,
  proxyHttpStatus,
  proxyRangeProtocol,
  playerParseOrDecode,
  proxyResumeRecovery,
  proxyRuntimeError,
  unknown,
}

extension BrightonFallbackReasonLabel on BrightonFallbackReason {
  String get shortLabel => switch (this) {
    BrightonFallbackReason.proxyResolveTimeout => 'resolve_timeout',
    BrightonFallbackReason.proxyResolveError => 'resolve_error',
    BrightonFallbackReason.proxyInitTimeout => 'init_timeout',
    BrightonFallbackReason.proxyHttpStatus => 'http_status',
    BrightonFallbackReason.proxyRangeProtocol => 'range_proto',
    BrightonFallbackReason.playerParseOrDecode => 'parse_decode',
    BrightonFallbackReason.proxyResumeRecovery => 'resume_recover',
    BrightonFallbackReason.proxyRuntimeError => 'runtime',
    BrightonFallbackReason.unknown => 'unknown',
  };
}

/// Monotonic time since controller creation. No URL, token or headers are stored.
class BrightonPlaybackEvent {
  const BrightonPlaybackEvent({
    required this.type,
    required this.elapsed,
    required this.generation,
    this.route,
    this.operationId,
    this.position,
    this.fallbackReason,
    this.mediaId,
  });

  final BrightonPlaybackEventType type;
  final Duration elapsed;
  final int generation;
  final BrightonPlaybackRoute? route;
  final int? operationId;
  final Duration? position;
  final BrightonFallbackReason? fallbackReason;
  final String? mediaId;
}
