import 'package:brighton_native_android/feed_playback.dart';
import 'package:flutter/material.dart';
import 'package:brighton_video_player/brighton_feed.dart';

import 'native_feed_demo_page.dart';
import 'video_samples.dart';

class AndroidFeedDemoPage extends StatefulWidget {
  const AndroidFeedDemoPage({
    super.key,
    required this.samples,
    this.initialIndex = 0,
    this.loadPage,
    this.routeObserver,
  });
  final List<VideoSample> samples;
  final int initialIndex;
  final BrightonFeedLoader<VideoSample>? loadPage;
  final RouteObserver<PageRoute<dynamic>>? routeObserver;
  @override
  State<AndroidFeedDemoPage> createState() => _AndroidFeedDemoPageState();
}

class _AndroidFeedDemoPageState extends State<AndroidFeedDemoPage> {
  final _playback = BrightonAndroidFeedPlayback();
  @override
  Widget build(BuildContext context) => NativeFeedDemoPage(
    samples: widget.samples,
    initialIndex: widget.initialIndex,
    loadPage: widget.loadPage,
    routeObserver: widget.routeObserver,
    playback: _playback,
    snapshot: _playback.snapshot,
    disableL3: _playback.disableL3,
  );
}
