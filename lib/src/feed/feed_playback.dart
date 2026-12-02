import 'package:flutter/widgets.dart';
import '../engine/resource.dart';

/// Authorized media identity, separate from the business item's display data.
class BrightonFeedMedia {
  const BrightonFeedMedia({required this.source, required this.contentLength});
  final MediaSource source;
  final int contentLength;
}

@immutable
class BrightonFeedProgress {
  const BrightonFeedProgress({
    this.itemId,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.playing = false,
    this.buffering = false,
    this.error,
  });
  final String? itemId;
  final Duration position, duration;
  final bool playing, buffering;
  final Object? error;
}

/// Native adapters implement this boundary; metadata pagination stays in Flutter.
abstract class BrightonFeedPlayback extends ChangeNotifier {
  final progress = ValueNotifier(const BrightonFeedProgress());
  String? get displayedItemId;
  String? get activeItemId;
  bool get playingIntent;
  Future<void> open();
  Future<void> reset();
  Future<bool> select(String itemId, BrightonFeedMedia media);

  /// Optional budget for one selection, shared by its bounded recovery attempt.
  /// Null preserves an adapter's existing startup/selection policy.
  Duration? get selectionTimeout => null;

  /// Budget-aware adapters must retire unfinished work before this completes.
  /// Mandatory native cleanup may outlive the media-work budget.
  Future<bool> selectWithin(
    String itemId,
    BrightonFeedMedia media,
    Duration timeout,
  ) => select(itemId, media);
  Future<void> warm(BrightonFeedMedia media);

  /// Optional bounded data-only preload. No player/decoder is allocated.
  /// False means the current video's buffer did not permit speculative I/O.
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async => false;

  /// False when native resource pressure has reduced this route to data preload.
  bool get usesDecodedPreload => true;
  bool isReady(BrightonFeedMedia media);

  /// Native preparation yielded to current playback; this is not a load error.
  bool waitsForCurrentBuffer(BrightonFeedMedia media) => false;
  Widget buildVideo(BuildContext context);
  Future<void> setPlaying(bool playing);
  Future<bool> seek(Duration position);
  Future<void> suspend();
  Future<void> foreground();
  Map<String, Object?> get diagnostics;
  Future<void> close();
}
