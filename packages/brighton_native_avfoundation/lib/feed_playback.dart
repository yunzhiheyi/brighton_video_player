import 'dart:async';
import 'dart:math' as math;

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'brighton_native_avfoundation.dart' as backend;
import 'feed_session.dart';
import 'range_cache.dart';

/// One native Feed route. The Flutter component owns metadata and overlays.
class BrightonIOSFeedPlayback
    extends
        BaseNativeFeedPlayback<BrightonIOSFeedEntry, BrightonIOSFeedSession> {
  BrightonIOSFeedPlayback({super.fit});

  @override
  void ensurePlatformRegistered() {
    if (VideoPlayerPlatform.instance is! backend.AVFoundationVideoPlayer) {
      backend.AVFoundationVideoPlayer.registerWith();
    }
  }

  @override
  Future<BrightonIOSFeedSession> openSession() =>
      BrightonIOSFeedSession.open(maxPlayers: 3);

  @override
  BrightonIOSFeedEntry createEntry(BrightonFeedMedia media) =>
      BrightonIOSFeedEntry(
        source: media.source,
        contentLength: media.contentLength,
      );

  @override
  Future<bool> checkPrefetchAllowed(BrightonIOSFeedSession feed) =>
      feed.queryMayPrefetchData();

  @override
  bool get monitorPrefetchWater => true;

  @override
  Future<NativeCacheLeaseHandle> registerPrefetchLease(
    BrightonFeedMedia media,
  ) => BrightonIOSRangeCache().register(
    media.source,
    contentLength: media.contentLength,
  );

  @override
  NativePrefetchHandle startPrefetchTask(
    NativeCacheLeaseHandle lease,
    int length,
  ) => (lease as BrightonIOSRangeLease).prefetch(
    length: math.min(256 * 1024, length),
    includeMetadata: true,
  );

  @override
  Widget buildSessionVideo(
    BuildContext context,
    BrightonIOSFeedSession feed,
    VideoPlayerController player,
  ) => BrightonFeedVideoLayout(
    aspectRatio: player.value.aspectRatio,
    fit: fit,
    child: VideoPlayer(player, key: ValueKey(player)),
  );
}
