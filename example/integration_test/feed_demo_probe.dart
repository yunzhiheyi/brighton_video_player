import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter_test/flutter_test.dart';

/// Observe the public SDK state, independent of the product's visible copy.
BrightonFeedController<VideoSample>? demoFeed(WidgetTester tester) {
  final views = find.byType(BrightonFeedView<VideoSample>).evaluate();
  return views.length == 1
      ? (views.single.widget as BrightonFeedView<VideoSample>).controller
      : null;
}

bool demoReady(WidgetTester tester) {
  final feed = demoFeed(tester);
  final item = feed?.currentItem;
  return feed != null &&
      item != null &&
      !feed.switching &&
      feed.playbackError == null &&
      feed.playback.activeItemId == feed.itemId(item) &&
      feed.playback.displayedItemId == feed.itemId(item);
}

bool demoNeighbourReady(WidgetTester tester) {
  final feed = demoFeed(tester);
  return demoReady(tester) &&
      feed != null &&
      feed.index + 1 < feed.items.length &&
      feed.playback.isReady(feed.mediaBuilder(feed.items[feed.index + 1]));
}

bool demoReused(WidgetTester tester) {
  final history = demoFeed(tester)?.playback.diagnostics['events'];
  if (!demoReady(tester) || history is! List) return false;
  final activations = history.whereType<Map>().where(
    (e) => e['type'] == 'activation',
  );
  return activations.isNotEmpty && activations.last['path'] == 'l3_reuse';
}
