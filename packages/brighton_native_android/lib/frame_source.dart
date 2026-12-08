import 'package:flutter/services.dart';
import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';

/// Polls while armed for at most one metadata and one first-render signal.
/// Stops after both signals or the deadline; sends no per-frame messages.
class BrightonAndroidFrameSource extends PollingNativeFrameSource {
  BrightonAndroidFrameSource({super.observationWindow})
    : super(
        channel: const MethodChannel('brighton.dev/android_frame_evidence'),
      );

  @override
  bool parsePushEvent(
    Object? raw,
    int wantedTicket,
    Set<BrightonFrameEvidence> seen,
    void Function(BrightonOutputFrame frame) emit,
  ) => parsePollResult(
    raw is Map ? <Object?>[raw] : raw,
    wantedTicket,
    seen,
    emit,
  );

  @override
  bool parsePollResult(
    Object? raw,
    int wantedTicket,
    Set<BrightonFrameEvidence> seen,
    void Function(BrightonOutputFrame frame) emit,
  ) {
    if (raw is! List) return false;
    for (final value in raw) {
      final frame = BrightonOutputFrame.tryParse(value);
      if (frame != null &&
          frame.evidence != BrightonFrameEvidence.textureBufferProvided &&
          frame.ticket == wantedTicket &&
          seen.add(frame.evidence)) {
        emit(frame);
      }
    }
    return seen.contains(BrightonFrameEvidence.aboutToRender) &&
        seen.contains(BrightonFrameEvidence.renderedFirstFrame);
  }
}
