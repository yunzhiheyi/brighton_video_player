import 'dart:async';

import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'frame_evidence.dart';

/// Shared push-first, polling-fallback [BrightonFrameSource] base class used by
/// both native Android and Apple AVFoundation adapters.
///
/// Subclasses supply their [channel] name and [parsePollResult] logic, keeping
/// arm/disarm ticket fencing, push event dispatch, fallback polling, observation
/// window resets, and stream lifecycle management consistent across platforms.
abstract class PollingNativeFrameSource implements BrightonFrameSource {
  PollingNativeFrameSource({
    required this.channel,
    this.observationWindow = const Duration(seconds: 3),
    this.pollInterval = const Duration(milliseconds: 50),
  }) {
    if (observationWindow <= Duration.zero) {
      throw ArgumentError('Expected a positive observation window');
    }
  }

  final MethodChannel channel;
  final Duration observationWindow;
  final Duration pollInterval;

  final _wanted = <int, int>{};
  final _wake = <int, void Function()>{};
  final _stop = <int, void Function()>{};

  static final _pushHandlers = <String, Map<int, void Function(Object?)>>{};
  static final _registeredChannels = <String>{};

  void _ensurePushHandler() {
    final name = channel.name;
    if (!_registeredChannels.add(name)) return;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'frame') return null;
      final args = call.arguments;
      if (args is! Map) return null;
      final playerId = args['playerId'];
      if (playerId is! int) return null;
      _pushHandlers[name]?[playerId]?.call(args['event']);
      return null;
    });
  }

  // This opt-in adapter is pinned to video_player 2.14.1. Keep its unstable
  // identifier access centralized here so the public controller never relies
  // on that API.
  int _id(Object player) {
    if (player is! VideoPlayerController) {
      throw ArgumentError('Expected a video controller');
    }
    // ignore: invalid_use_of_visible_for_testing_member
    return player.playerId;
  }

  /// Parses a pushed `'frame'` payload for [wantedTicket]. Defaults to
  /// delegating to [parsePollResult].
  bool parsePushEvent(
    Object? raw,
    int wantedTicket,
    Set<BrightonFrameEvidence> seen,
    void Function(BrightonOutputFrame frame) emit,
  ) => parsePollResult(raw, wantedTicket, seen, emit);

  /// Parses the platform `read` response for [wantedTicket], emitting any newly
  /// observed [BrightonOutputFrame]s via [emit] and recording seen evidence
  /// kinds in [seen]. Returns `true` when all expected evidence for this ticket
  /// has been received and observation should stop.
  bool parsePollResult(
    Object? raw,
    int wantedTicket,
    Set<BrightonFrameEvidence> seen,
    void Function(BrightonOutputFrame frame) emit,
  );

  @override
  Future<bool> arm(Object player, BrightonFrameRequest request) async {
    _ensurePushHandler();
    final playerId = _id(player);
    if ((_wanted[playerId] ?? -1) > request.ticket) return false;
    _wanted[playerId] = request.ticket;
    final armed =
        await channel.invokeMethod<bool>('arm', {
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
    await channel.invokeMethod<void>('disarm', {
      'playerId': playerId,
      'ticket': throughTicket,
    });
  }

  @override
  Stream<BrightonOutputFrame> watch(Object player) {
    _ensurePushHandler();
    final playerId = _id(player);
    late final StreamController<BrightonOutputFrame> events;
    Timer? timer, deadline;
    var reading = false, cancelled = false;
    final seen = <BrightonFrameEvidence>{};

    void stop() {
      timer?.cancel();
      deadline?.cancel();
      timer = null;
      deadline = null;
    }

    void deliverRaw(Object? raw, {required bool fromPush}) {
      final wantedTicket = _wanted[playerId];
      if (cancelled || wantedTicket == null) return;
      final parser = fromPush ? parsePushEvent : parsePollResult;
      final done = parser(raw, wantedTicket, seen, (frame) {
        if (!cancelled) events.add(frame);
      });
      if (done && _wanted[playerId] == wantedTicket) {
        _wanted.remove(playerId);
        stop();
      }
    }

    Future<void> read() async {
      if (reading || cancelled || !_wanted.containsKey(playerId)) return;
      reading = true;
      try {
        final raw = await channel
            .invokeMethod<Object?>('read', {'playerId': playerId})
            .timeout(const Duration(seconds: 1));
        deliverRaw(raw, fromPush: false);
      } catch (_) {
        /* An unavailable/disposed backend provides no evidence. */
      } finally {
        reading = false;
      }
    }

    void push(Object? payload) => deliverRaw(payload, fromPush: true);

    void wake() {
      if (cancelled) return;
      stop();
      seen.clear();
      deadline = Timer(observationWindow, () {
        _wanted.remove(playerId);
        stop();
      });
      timer = Timer.periodic(pollInterval, (_) => unawaited(read()));
    }

    events = StreamController<BrightonOutputFrame>(
      onListen: () {
        _wake[playerId] = wake;
        _stop[playerId] = stop;
        _pushHandlers.putIfAbsent(channel.name, () => {})[playerId] = push;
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
        final handlers = _pushHandlers[channel.name];
        if (handlers != null && identical(handlers[playerId], push)) {
          handlers.remove(playerId);
        }
      },
    );
    return events.stream;
  }
}
