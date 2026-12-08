import 'package:video_player/video_player.dart';

/// Tracks the official controller's own EOF pause and seek commands without
/// replacing its event handling or changing the native backend.
class CompletionAwareVideoPlayerController extends VideoPlayerController {
  CompletionAwareVideoPlayerController(
    super.url, {
    super.httpHeaders,
    super.viewType,
    super.formatHint,
  }) : super.networkUrl();

  CompletionAwareVideoPlayerController.file(
    super.file, {
    super.httpHeaders,
    super.viewType,
  }) : super.file();

  CompletionAwareVideoPlayerController.asset(super.dataSource, {super.viewType})
    : super.asset();

  CompletionAwareVideoPlayerController.contentUri(
    super.contentUri, {
    super.viewType,
  }) : super.contentUri();

  Future<void>? _lastPause, _lastSeek;

  @override
  Future<void> pause() {
    final task = super.pause();
    _lastPause = task;
    return task;
  }

  @override
  Future<void> seekTo(Duration position) {
    final task = super.seekTo(position);
    _lastSeek = task;
    return task;
  }

  /// video_player 2.14.1 registers pause().then(seekToEnd) before publishing
  /// isCompleted. Its continuation therefore starts the end seek before this
  /// await resumes. Read _lastSeek *after* the pause has settled, so a user's
  /// rewind cannot be overwritten by that unfinished completion chain.
  Future<void> settleCompletion() async {
    await _lastPause;
    await _lastSeek;
  }
}
