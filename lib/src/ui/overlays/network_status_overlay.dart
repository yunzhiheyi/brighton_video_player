import 'dart:async';

import 'package:flutter/material.dart';

import '../../controller.dart';
import '../atoms/player_motion.dart';

/// Connectivity state rendered by [PlayerNetworkStatusOverlay].
enum BrightonNetworkStatus { normal, weak, offline, cellular }

/// Pure icon-only overlay for weak-network, offline, recovering, and cellular
/// playback confirmation states. Mount inside `BrightonVideoPlayer.overlays`
/// so all skins reuse it automatically.
class PlayerNetworkStatusOverlay extends StatefulWidget {
  const PlayerNetworkStatusOverlay({
    super.key,
    required this.controller,
    this.status = BrightonNetworkStatus.normal,
    this.blockOnCellular = false,
    this.onRetry,
    this.onAllowCellular,
    this.blurSigma = 14.0,
  });

  final BrightonVideoController controller;
  final BrightonNetworkStatus status;

  /// When true and [status] is [BrightonNetworkStatus.cellular], shows an
  /// icon-only confirmation gate until the user taps play.
  final bool blockOnCellular;
  final VoidCallback? onRetry;
  final VoidCallback? onAllowCellular;
  final double blurSigma;

  @override
  State<PlayerNetworkStatusOverlay> createState() =>
      _PlayerNetworkStatusOverlayState();
}

class _PlayerNetworkStatusOverlayState extends State<PlayerNetworkStatusOverlay>
    with SingleTickerProviderStateMixin {
  bool _cellularApproved = false;
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  bool get _isWeakOrRecovering =>
      widget.status == BrightonNetworkStatus.weak ||
      widget.controller.isRecovering;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncPulse);
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant PlayerNetworkStatusOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_syncPulse);
      widget.controller.addListener(_syncPulse);
    }
    if (widget.status != BrightonNetworkStatus.cellular) {
      _cellularApproved = false;
    }
    _syncPulse();
  }

  void _syncPulse() {
    if (!mounted) return;
    if (_isWeakOrRecovering) {
      if (!_pulse.isAnimating) _pulse.repeat(reverse: true);
    } else if (_pulse.isAnimating) {
      _pulse.stop();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncPulse);
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller.presentation,
      builder: (context, _) {
        final showCellularGate =
            widget.blockOnCellular &&
            widget.status == BrightonNetworkStatus.cellular &&
            !_cellularApproved;
        final showOffline = widget.status == BrightonNetworkStatus.offline;
        final showWeak =
            !showOffline && !showCellularGate && _isWeakOrRecovering;

        if (!showCellularGate && !showOffline && !showWeak) {
          return const SizedBox.shrink();
        }

        if (showOffline) {
          return Container(
            color: const Color(0x99000000),
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.wifi_off_rounded,
                  color: Color(0xFFFF7875),
                  size: 26,
                ),
                const SizedBox(width: 12),
                SpringTapButton(
                  onTap:
                      widget.onRetry ??
                      () => unawaited(widget.controller.initialize()),
                  child: FrostedGlassPill(
                    blurSigma: widget.blurSigma,
                    width: 38,
                    height: 38,
                    child: const Center(
                      child: Icon(
                        Icons.refresh_rounded,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        if (showCellularGate) {
          return Container(
            color: const Color(0x8C000000),
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.signal_cellular_alt_rounded,
                  color: Color(0xFFFFD666),
                  size: 24,
                ),
                const SizedBox(width: 12),
                SpringTapButton(
                  onTap: () {
                    setState(() => _cellularApproved = true);
                    widget.onAllowCellular?.call();
                    unawaited(widget.controller.play());
                  },
                  child: FrostedGlassPill(
                    blurSigma: widget.blurSigma,
                    width: 40,
                    height: 40,
                    child: const Center(
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 22,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        final topInset =
            (widget.controller.isFullscreen
                ? MediaQuery.viewPaddingOf(context).top
                : 0.0) +
            12.0;

        return IgnorePointer(
          child: Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: EdgeInsets.only(top: topInset),
              child: FrostedGlassPill(
                blurSigma: widget.blurSigma,
                width: 34,
                height: 34,
                child: Center(
                  child: FadeTransition(
                    opacity: Tween<double>(
                      begin: 0.5,
                      end: 1.0,
                    ).animate(_pulse),
                    child: Icon(
                      widget.controller.isRecovering
                          ? Icons.sync_rounded
                          : Icons.wifi_1_bar_rounded,
                      color: const Color(0xFFFFD666),
                      size: 17,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
