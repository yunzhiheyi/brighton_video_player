import 'player_strings.dart';

/// Categorized playback error types surfaced by `BrightonVideoController`.
enum BrightonVideoErrorType {
  network,
  permission,
  timeout,
  notFound,
  server,
  unsupportedFormat,
  sourceUnavailable,
  unknown,
}

/// Maps a raw native/network error string to a structured [BrightonVideoErrorType].
BrightonVideoErrorType classifyVideoError(String raw) {
  final msg = raw.toLowerCase();

  if (msg.contains('timed out') || msg.contains('timeout')) {
    return BrightonVideoErrorType.timeout;
  }
  if (msg.contains('network connection was lost') ||
      msg.contains('socketexception') ||
      msg.contains('failed host lookup') ||
      msg.contains('connection reset') ||
      msg.contains('no route to host') ||
      msg.contains('network is unreachable')) {
    return BrightonVideoErrorType.network;
  }
  if (msg.contains('403') ||
      msg.contains('forbidden') ||
      msg.contains('permission') ||
      msg.contains('unauthorized') ||
      msg.contains('media access has expired') ||
      msg.contains('media request url has expired') ||
      msg.contains('not authorized') ||
      msg.contains('osstatus error -12660')) {
    return BrightonVideoErrorType.permission;
  }
  if (msg.contains('404') || msg.contains('not found')) {
    return BrightonVideoErrorType.notFound;
  }
  if (msg.contains('500') ||
      msg.contains('502') ||
      msg.contains('503') ||
      msg.contains('504') ||
      msg.contains('internal server error') ||
      msg.contains('bad gateway') ||
      msg.contains('service unavailable')) {
    return BrightonVideoErrorType.server;
  }
  if (msg.contains('unsupported') ||
      msg.contains('codec') ||
      msg.contains('format') ||
      msg.contains('decode')) {
    return BrightonVideoErrorType.unsupportedFormat;
  }
  if (msg.contains('source error') ||
      msg.contains('proxy') ||
      msg.contains('media player error')) {
    return BrightonVideoErrorType.sourceUnavailable;
  }
  return BrightonVideoErrorType.unknown;
}

/// Returns a concise user-facing message for a classified error type.
String localizedVideoErrorMessage(
  BrightonVideoErrorType type, {
  BrightonPlayerStrings strings = BrightonPlayerStrings.zh,
}) => strings.errorMessage(type);
