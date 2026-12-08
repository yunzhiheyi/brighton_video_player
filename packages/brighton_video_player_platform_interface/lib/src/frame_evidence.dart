enum BrightonFrameEvidence {
  textureBufferProvided('texture_buffer_provided'),
  aboutToRender('video_frame_about_to_render'),
  renderedFirstFrame('rendered_first_frame');

  const BrightonFrameEvidence(this.wireName);
  final String wireName;
}

/// Optional backend contract. No initialization/position event is a frame.
abstract interface class BrightonFrameSource {
  Stream<BrightonOutputFrame> watch(Object player);
  Future<bool> arm(Object player, BrightonFrameRequest request);
  Future<void> disarm(Object player, int throughTicket);
}

class BrightonFrameBinding {
  BrightonFrameBinding({required this.source, required this.resourceDigest}) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(resourceDigest)) {
      throw ArgumentError('Expected a resource identity digest');
    }
  }
  final BrightonFrameSource source;
  final String resourceDigest;
}

class BrightonFrameRequest {
  const BrightonFrameRequest({
    required this.ticket,
    required this.resourceDigest,
    required this.sessionId,
    required this.generation,
    required this.operationId,
    required this.surfaceGeneration,
    this.target,
  });
  final int ticket, sessionId, generation, operationId, surfaceGeneration;
  final String resourceDigest;
  final Duration? target;
  Map<String, Object?> toJson() => {
    'ticket': ticket,
    'resourceDigest': resourceDigest,
    'sessionId': sessionId,
    'generation': generation,
    'operationId': operationId,
    'surfaceGeneration': surfaceGeneration,
    if (target != null) 'targetMs': target!.inMicroseconds / 1000,
  };
  bool accepts(BrightonOutputFrame frame) =>
      frame.ticket == ticket &&
      frame.resourceDigest == resourceDigest &&
      frame.sessionId == sessionId &&
      frame.generation == generation &&
      frame.operationId == operationId &&
      frame.surfaceGeneration == surfaceGeneration &&
      frame.target == target &&
      (frame.evidence == BrightonFrameEvidence.renderedFirstFrame
          ? frame.pts == null
          : frame.pts != null) &&
      (target == null ||
          frame.evidence == BrightonFrameEvidence.renderedFirstFrame ||
          (frame.pts != null &&
              (frame.pts! - target!).abs() <=
                  const Duration(milliseconds: 500)));
}

/// A native observation after arming, with its original evidence level.
/// Rendering metadata has a PTS; the first-render callback has no PTS and
/// cannot verify a seek target. None of these events confirms OS visibility.
class BrightonOutputFrame {
  const BrightonOutputFrame({
    required this.ticket,
    required this.resourceDigest,
    required this.sessionId,
    required this.generation,
    required this.operationId,
    required this.surfaceGeneration,
    required this.pts,
    required this.nativeUptimeMs,
    this.evidence = BrightonFrameEvidence.textureBufferProvided,
    this.target,
  });
  final int ticket, sessionId, generation, operationId, surfaceGeneration;
  final String resourceDigest;
  final Duration? pts;
  final BrightonFrameEvidence evidence;
  final Duration? target;
  final double nativeUptimeMs;
  static BrightonOutputFrame? tryParse(Object? value) {
    if (value is! Map ||
        !BrightonFrameEvidence.values.any(
          (e) => e.wireName == value['evidence'],
        ) ||
        value['resourceDigest'] is! String ||
        !RegExp(
          r'^[0-9a-f]{64}$',
        ).hasMatch(value['resourceDigest'] as String)) {
      return null;
    }
    for (final key in [
      'ticket',
      'sessionId',
      'generation',
      'operationId',
      'surfaceGeneration',
    ]) {
      if (value[key] is! int || (value[key] as int) < 0) return null;
    }
    final evidence = BrightonFrameEvidence.values.firstWhere(
      (e) => e.wireName == value['evidence'],
    );
    if (evidence == BrightonFrameEvidence.renderedFirstFrame &&
        value['ptsMs'] != null) {
      return null;
    }
    for (final key in ['ptsMs', 'nativeUptimeMs']) {
      if (key == 'ptsMs' &&
          evidence == BrightonFrameEvidence.renderedFirstFrame) {
        continue;
      }
      if (value[key] is! num ||
          !(value[key] as num).isFinite ||
          (value[key] as num) < 0 ||
          (value[key] as num) > 9e12) {
        return null;
      }
    }
    final target = value['targetMs'];
    if (target != null &&
        (target is! num || !target.isFinite || target < 0 || target > 9e12)) {
      return null;
    }
    return BrightonOutputFrame(
      ticket: value['ticket'] as int,
      resourceDigest: value['resourceDigest'] as String,
      sessionId: value['sessionId'] as int,
      generation: value['generation'] as int,
      operationId: value['operationId'] as int,
      surfaceGeneration: value['surfaceGeneration'] as int,
      pts: value['ptsMs'] == null
          ? null
          : Duration(microseconds: ((value['ptsMs'] as num) * 1000).round()),
      evidence: evidence,
      nativeUptimeMs: (value['nativeUptimeMs'] as num).toDouble(),
      target: target == null
          ? null
          : Duration(microseconds: ((target as num) * 1000).round()),
    );
  }

  Map<String, Object?> toJson() => {
    'ticket': ticket,
    'resourceDigest': resourceDigest,
    'sessionId': sessionId,
    'generation': generation,
    'operationId': operationId,
    'surfaceGeneration': surfaceGeneration,
    if (pts != null) 'ptsMs': pts!.inMicroseconds / 1000,
    if (target != null) 'targetMs': target!.inMicroseconds / 1000,
    'nativeUptimeMs': nativeUptimeMs,
    'evidence': evidence.wireName,
    'visibleFrameEvidence': 'unavailable',
  };
}
