import 'dart:async';

import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:brighton_video_player/brighton_video_player.dart';

/// Polls only while armed, stopping after one fresh buffer. No per-frame
/// platform messages or background polling after successful observation.
class BrightonAVFrameSource implements BrightonFrameSource {
  BrightonAVFrameSource({this.observationWindow = const Duration(seconds: 3)}) {
    if (observationWindow <= Duration.zero) {
      throw ArgumentError('Expected a positive observation window');
    }
  }
  final Duration observationWindow;
  static const _channel = MethodChannel('brighton.dev/frame_evidence');
  // This opt-in adapter is pinned to video_player 2.14.1. Keep its unstable
  // identifier access here so the public controller never relies on that API.
  int _id(Object player) {
    if (player is! VideoPlayerController) {
      throw ArgumentError('Expected a video controller');
    }
    // ignore: invalid_use_of_visible_for_testing_member
    return player.playerId;
  }

  final _wanted = <int, int>{};
  final _wake = <int, void Function()>{};
  final _stop = <int, void Function()>{};
  @override
  Future<bool> arm(Object player, BrightonFrameRequest request) async {
    final playerId = _id(player);
    if ((_wanted[playerId] ?? -1) > request.ticket) return false;
    _wanted[playerId] = request.ticket;
    final armed =
        await _channel.invokeMethod<bool>('arm', {
          'playerId': playerId,
          ...request.toJson(),
        }) ??
        false;
    if (_wanted[playerId] == request.ticket) {
      if (armed) {
        _wake[playerId]?.call();
      } else {
        _wanted.remove(playerId);
        _stop[playerId]?.call();
      }
    }
    return armed;
  }

  @override
  Future<void> disarm(Object player, int throughTicket) async {
    final playerId = _id(player);
    if ((_wanted[playerId] ?? -1) <= throughTicket) {
      _wanted.remove(playerId);
      _stop[playerId]?.call();
    }
    await _channel.invokeMethod<void>('disarm', {
      'playerId': playerId,
      'ticket': throughTicket,
    });
  }

  @override
  Stream<BrightonOutputFrame> watch(Object player) {
    final playerId = _id(player);
    late final StreamController<BrightonOutputFrame> events;
    Timer? timer, deadline;
    var reading = false, cancelled = false;
    void stop() {
      timer?.cancel();
      deadline?.cancel();
      timer = null;
      deadline = null;
    }

    Future<void> read() async {
      if (reading || cancelled || !_wanted.containsKey(playerId)) return;
      reading = true;
      try {
        final raw = await _channel
            .invokeMethod<Object?>('read', {'playerId': playerId})
            .timeout(const Duration(seconds: 1));
        final frame = BrightonOutputFrame.tryParse(raw);
        if (!cancelled &&
            frame != null &&
            frame.evidence == BrightonFrameEvidence.textureBufferProvided &&
            frame.ticket == _wanted[playerId]) {
          _wanted.remove(playerId);
          stop();
          events.add(frame);
        }
      } catch (_) {
        /* An unavailable/disposed backend provides no evidence. */
      } finally {
        reading = false;
      }
    }

    void wake() {
      if (cancelled || timer != null) return;
      deadline = Timer(observationWindow, () {
        _wanted.remove(playerId);
        stop();
      });
      timer = Timer.periodic(
        const Duration(milliseconds: 50),
        (_) => unawaited(read()),
      );
    }

    events = StreamController<BrightonOutputFrame>(
      onListen: () {
        _wake[playerId] = wake;
        _stop[playerId] = stop;
        if (_wanted.containsKey(playerId)) wake();
      },
      onCancel: () {
        cancelled = true;
        stop();
        if (identical(_wake[playerId], wake)) {
          _wake.remove(playerId);
          _stop.remove(playerId);
          _wanted.remove(playerId);
        }
      },
    );
    return events.stream;
  }
}
