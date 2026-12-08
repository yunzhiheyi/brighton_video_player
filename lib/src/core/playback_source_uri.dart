import 'dart:io';

/// Parses an HTTP(S) URL, local file path/URI, Flutter asset path, or
/// Android `content://` URI into a normalized [Uri].
Uri? parsePlaybackSourceUri(String source) {
  final file = File(source);
  if (file.isAbsolute || source.startsWith('./') || source.startsWith('../')) {
    return file.absolute.uri;
  }
  if (source.startsWith('assets/')) {
    return Uri(scheme: 'asset', path: '/$source');
  }
  return Uri.tryParse(source);
}

/// Returns true for local-only playback schemes (`file`, `asset`, `content`).
bool isLocalPlaybackUri(Uri? uri) => switch (uri?.scheme) {
  'file' || 'asset' || 'content' => true,
  _ => false,
};

/// Returns true when [uri] points to a local loopback proxy distinct from [sourceUri].
bool isLoopbackProxyUri(Uri? uri, Uri? sourceUri) =>
    uri != null &&
    !isLocalPlaybackUri(uri) &&
    (uri.host == '127.0.0.1' || uri.host == 'localhost') &&
    uri != sourceUri;

/// Clamps [target] within `[Duration.zero, duration]` when [duration] is known.
Duration clampPlaybackSeek(Duration target, Duration duration) =>
    target < Duration.zero
    ? Duration.zero
    : duration > Duration.zero && target > duration
    ? duration
    : target;
