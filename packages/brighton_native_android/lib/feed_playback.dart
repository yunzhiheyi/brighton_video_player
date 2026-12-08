import 'dart:async';
import 'dart:math' as math;

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'brighton_native_android.dart' as backend;
import 'feed_session.dart';
import 'shared_cache.dart';

/// One native Feed route. The Flutter component owns metadata and overlays.
class BrightonAndroidFeedPlayback
    extends
        BaseNativeFeedPlayback<
          BrightonAndroidFeedEntry,
          BrightonAndroidFeedSession
        > {
  BrightonAndroidFeedPlayback({super.fit});

  @override
  void ensurePlatformRegistered() {
    if (VideoPlayerPlatform.instance is! backend.AndroidVideoPlayer) {
      backend.AndroidVideoPlayer.registerWith();
    }
  }

  @override
  Future<BrightonAndroidFeedSession> openSession() =>
      BrightonAndroidFeedSession.open(maxPlayers: 3);

  @override
  BrightonAndroidFeedEntry createEntry(BrightonFeedMedia media) =>
      BrightonAndroidFeedEntry(
        source: media.source,
        contentLength: media.contentLength,
      );

  @override
  Future<bool> checkPrefetchAllowed(BrightonAndroidFeedSession feed) async {
    final state = await feed.snapshot();
    return state['mayWarmDeep'] == true;
  }

  @override
  Future<NativeCacheLeaseHandle> registerPrefetchLease(
    BrightonFeedMedia media,
  ) => BrightonAndroidSharedCache().register(
    media.source,
    contentLength: media.contentLength,
  );

  @override
  NativePrefetchHandle startPrefetchTask(
    NativeCacheLeaseHandle lease,
    int length,
  ) => (lease as BrightonNativeCacheLease).prefetch(
    length: math.min(256 * 1024, length),
  );

  @override
  Widget buildSessionVideo(
    BuildContext context,
    BrightonAndroidFeedSession feed,
    VideoPlayerController player,
  ) => BrightonAndroidFeedView(session: feed, fit: fit);
}
