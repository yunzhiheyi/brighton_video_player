import 'dart:async';

import 'package:video_player/video_player.dart';

import '../frame_evidence.dart';

/// Encapsulates optional frame-output evidence arming, disarming, and stream
/// filtering for [BrightonVideoController].
class BrightonFrameEvidenceTracker {
  BrightonFrameEvidenceTracker({this.binding});

  final BrightonFrameBinding? binding;

  static int _nextFrameSession = 0;
  static int _nextFrameTicket = 0;

  final int _frameSession = ++_nextFrameSession;
  int _outputGeneration = 0;
  bool _outputActive = false;
  BrightonFrameRequest? _frameRequest;
  final Set<BrightonFrameEvidence> _acceptedFrameEvidence = {};
  BrightonOutputFrame? _lastOutputFrame;
  StreamSubscription<BrightonOutputFrame>? _frameSubscription;
  final StreamController<BrightonOutputFrame> _outputFrames =
      StreamController<BrightonOutputFrame>.broadcast();

  BrightonOutputFrame? get lastOutputFrame => _lastOutputFrame;
  Stream<BrightonOutputFrame> get outputFrames => _outputFrames.stream;

  void setOutputActive({
    required bool active,
    required bool isDisposed,
    required VideoPlayerController? player,
    required int generation,
    required int seekRevision,
    Duration? target,
    int? operationId,
  }) {
    if (isDisposed || active == _outputActive) return;
    _outputActive = active;
    ++_outputGeneration;
    invalidate(player);
    if (active) {
      unawaited(
        arm(
          player: player,
          isDisposed: isDisposed,
          generation: generation,
          seekRevision: seekRevision,
          target: target,
          operationId: operationId,
        ),
      );
    }
  }

  void invalidate(VideoPlayerController? player) {
    _frameRequest = null;
    _acceptedFrameEvidence.clear();
    _lastOutputFrame = null;
    final currentBinding = binding;
    if (player != null && currentBinding != null) {
      unawaited(
        Future<void>.sync(
          () => currentBinding.source.disarm(player, ++_nextFrameTicket),
        ).timeout(const Duration(milliseconds: 250)).catchError((Object _) {}),
      );
    }
  }

  Future<void> arm({
    required VideoPlayerController? player,
    required bool isDisposed,
    required int generation,
    required int seekRevision,
    Duration? target,
    int? operationId,
  }) async {
    final currentBinding = binding;
    if (currentBinding == null ||
        player == null ||
        !_outputActive ||
        isDisposed) {
      return;
    }
    final request = BrightonFrameRequest(
      ticket: ++_nextFrameTicket,
      resourceDigest: currentBinding.resourceDigest,
      sessionId: _frameSession,
      generation: generation,
      operationId: operationId ?? seekRevision,
      surfaceGeneration: _outputGeneration,
      target: target,
    );
    _frameRequest = request;
    _acceptedFrameEvidence.clear();
    _lastOutputFrame = null;
    try {
      final armed = await currentBinding.source
          .arm(player, request)
          .timeout(const Duration(milliseconds: 250));
      if (!armed && identical(_frameRequest, request)) _frameRequest = null;
    } catch (_) {
      if (identical(_frameRequest, request)) {
        _frameRequest = null;
        unawaited(
          currentBinding.source
              .disarm(player, request.ticket)
              .timeout(const Duration(milliseconds: 250))
              .catchError((Object _) {}),
        );
      }
    }
  }

  void watch({
    required VideoPlayerController player,
    required int generation,
    required bool Function() isDisposed,
    required bool Function() isCurrentPlayer,
    required int Function() getSeekRevision,
    Duration? target,
    int? operationId,
    void Function(BrightonOutputFrame frame)? onFrameObserved,
  }) {
    final currentBinding = binding;
    if (currentBinding == null) return;
    try {
      _frameSubscription = currentBinding.source.watch(player).listen((frame) {
        final request = _frameRequest;
        if (!isCurrentPlayer() ||
            !_outputActive ||
            request == null ||
            frame.operationId != getSeekRevision() ||
            !request.accepts(frame)) {
          return;
        }
        if (!_acceptedFrameEvidence.add(frame.evidence)) return;
        // First-render callback has no PTS and cannot satisfy a target-frame observation.
        if (frame.pts != null) _lastOutputFrame = frame;
        onFrameObserved?.call(frame);
        if (!_outputFrames.isClosed) _outputFrames.add(frame);
      }, onError: (Object _) {});
      unawaited(
        arm(
          player: player,
          isDisposed: isDisposed(),
          generation: generation,
          seekRevision: getSeekRevision(),
          target: target,
          operationId: operationId,
        ),
      );
    } catch (_) {
      // An optional evidence provider must not change playback availability.
    }
  }

  void detach(VideoPlayerController? player) {
    invalidate(player);
    unawaited(_frameSubscription?.cancel().catchError((Object _) {}));
    _frameSubscription = null;
  }

  void dispose() {
    unawaited(_outputFrames.close());
  }
}
