import 'dart:async';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/widgets.dart';

BrightonFeedMedia media(String id) => BrightonFeedMedia(
  source: MediaSource(
    key: ResourceKey(
      tenant: 'test',
      permissionScope: 'user',
      contentId: id,
      assetVersion: 'v1',
    ),
    uri: Uri.parse('https://media.example/$id.mp4'),
    expectedETag: '"v1"',
  ),
  contentLength: 1000000,
);

class FakePlayback extends BrightonFeedPlayback {
  String? active, displayed;
  bool intent = true, closed = false, decoded = true, prepared = true;
  bool waitingForBuffer = false;
  @override
  bool waitsForCurrentBuffer(BrightonFeedMedia media) => waitingForBuffer;
  int resets = 0, closes = 0;
  final selections = <String>[], warms = <String>[], seeks = <Duration>[];
  Future<bool> Function(String id)? selecting;
  Completer<bool>? seekGate;
  @override
  String? get activeItemId => active;
  @override
  String? get displayedItemId => displayed;
  @override
  bool get playingIntent => intent;
  @override
  Future<void> open() async {}
  @override
  Future<void> reset() async {
    resets++;
    active = displayed = null;
  }

  @override
  Future<bool> select(String id, BrightonFeedMedia media) async {
    selections.add(id);
    final ok = await (selecting?.call(id) ?? Future.value(true));
    if (ok && !closed && id == selections.last) {
      active = displayed = id;
      progress.value = BrightonFeedProgress(
        itemId: id,
        duration: const Duration(seconds: 60),
        playing: intent,
      );
      notifyListeners();
    }
    return ok;
  }

  @override
  Future<void> warm(BrightonFeedMedia media) async {
    warms.add(media.source.key.contentId);
  }

  @override
  bool isReady(BrightonFeedMedia media) => prepared;
  @override
  bool get usesDecodedPreload => decoded;
  @override
  Widget buildVideo(BuildContext context) =>
      const ColoredBox(color: Color(0xff123456));
  @override
  Future<void> setPlaying(bool playing) async {
    intent = playing;
    notifyListeners();
  }

  @override
  Future<bool> seek(Duration position) async {
    seeks.add(position);
    return await (seekGate?.future ?? Future.value(true));
  }

  @override
  Future<void> suspend() async {
    intent = false;
    notifyListeners();
  }

  @override
  Future<void> foreground() async {}
  @override
  Map<String, Object?> get diagnostics => {};
  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    closes++;
  }

  @override
  void dispose() {
    progress.dispose();
    super.dispose();
  }
}

BrightonFeedController<String> controller(
  FakePlayback playback,
  BrightonFeedLoader<String> loader, {
  int loadAhead = 1,
  Duration requestTimeout = const Duration(seconds: 15),
}) => BrightonFeedController<String>(
  loadPage: loader,
  itemId: (id) => id,
  mediaBuilder: media,
  playback: playback,
  loadAhead: loadAhead,
  requestTimeout: requestTimeout,
);
BrightonFeedPage<String> page(
  List<String> items, {
  bool more = false,
  Object? cursor,
}) => BrightonFeedPage(items: items, hasMore: more, nextCursor: cursor);
Future<void> flush() => Future<void>.delayed(Duration.zero);
