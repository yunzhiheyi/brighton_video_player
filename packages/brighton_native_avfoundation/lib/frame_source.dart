import 'package:flutter/services.dart';
import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';

/// Polls only while armed, stopping after one fresh buffer. No per-frame
/// platform messages or background polling after successful observation.
class BrightonAVFrameSource extends PollingNativeFrameSource {
  BrightonAVFrameSource({super.observationWindow})
    : super(channel: const MethodChannel('brighton.dev/frame_evidence'));

  @override
  bool parsePollResult(
    Object? raw,
    int wantedTicket,
    Set<BrightonFrameEvidence> seen,
    void Function(BrightonOutputFrame frame) emit,
  ) {
    final frame = BrightonOutputFrame.tryParse(raw);
    if (frame != null &&
        frame.evidence == BrightonFrameEvidence.textureBufferProvided &&
        frame.ticket == wantedTicket) {
      emit(frame);
      return true;
    }
    return false;
  }
}
