import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import '../cache_adapter.dart';
import '../completion_aware_player.dart';
import 'media_format.dart';

enum BrightonPlaybackStrategy { auto, directOnly, proxyPreferred }

/// Injectable creation of the native player, including its rendering mode.
typedef BrightonPlayerFactory =
    VideoPlayerController Function(
      Uri uri,
      Map<String, String> headers,
      VideoViewType viewType,
    );

/// Determines whether the playback controller should prefer the local loopback
/// proxy route based on [strategy], [mediaFormat], and optional [cacheAdapter]
/// hints.
///
/// Adaptive streaming formats (HLS / DASH) always bypass the single-file Range
/// proxy and route directly to the native streaming pipeline.
bool shouldPreferProxyPlayback({
  required BrightonPlaybackStrategy strategy,
  required VideoCacheAdapter cacheAdapter,
  required String sourceUrl,
  required Map<String, String> headers,
  BrightonMediaFormat mediaFormat = BrightonMediaFormat.auto,
}) {
  final effective = resolveMediaFormat(sourceUrl, declared: mediaFormat);
  if (!effective.supportsRangeProxy) return false;
  switch (strategy) {
    case BrightonPlaybackStrategy.directOnly:
      return false;
    case BrightonPlaybackStrategy.proxyPreferred:
      return true;
    case BrightonPlaybackStrategy.auto:
      try {
        return cacheAdapter is VideoCachePlaybackHint &&
            (cacheAdapter as VideoCachePlaybackHint).hasFullCacheHint(
              sourceUrl,
              headers: headers,
            );
      } catch (_) {
        return false;
      }
  }
}

/// Creates the default [CompletionAwareVideoPlayerController] for local files,
/// Flutter assets, Android content URIs, or network HTTP(S) streams.
VideoPlayerController createDefaultNativeVideoPlayer(
  Uri uri,
  Map<String, String> headers,
  VideoViewType type, {
  VideoFormat? formatHint,
}) {
  switch (uri.scheme) {
    case 'file':
      return CompletionAwareVideoPlayerController.file(
        File.fromUri(uri),
        httpHeaders: headers,
        viewType: type,
      );
    case 'asset':
      final asset = uri.pathSegments.join('/');
      if (uri.host.isNotEmpty || asset.isEmpty) {
        throw ArgumentError(
          'Expected a Flutter asset URI such as asset:///assets/video.mp4',
        );
      }
      return CompletionAwareVideoPlayerController.asset(asset, viewType: type);
    case 'content':
      if (defaultTargetPlatform != TargetPlatform.android) {
        throw UnsupportedError('Android content URIs require Android');
      }
      return CompletionAwareVideoPlayerController.contentUri(
        uri,
        viewType: type,
      );
    default:
      return CompletionAwareVideoPlayerController(
        uri,
        httpHeaders: headers,
        viewType: type,
        formatHint: formatHint,
      );
  }
}
