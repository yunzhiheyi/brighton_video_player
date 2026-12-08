import 'dart:async';

import 'package:flutter/material.dart';

import '../../controller.dart';
import '../../diagnostics.dart';
import '../../engine/span_cache.dart';

/// Compact, non-interactive developer diagnostics HUD overlay showing real-time
/// playback telemetry: route, TTFF, init latency, buffering ratio/stalls,
/// resolution/fit, optional disk [SpanCacheStats], and optional Feed L1/L2
/// prewarm status.
class BrightonDiagnosticsOverlay extends StatefulWidget {
  const BrightonDiagnosticsOverlay({
    super.key,
    required this.controller,
    this.visible = true,
    this.cacheStatsLoader,
    this.l2WarmSlotCount,
    this.l1PrefetchedCount,
    this.l1ActivePrefetchIndex,
    this.isMemoryDegraded = false,
    this.alignment = Alignment.topLeft,
    this.margin = const EdgeInsets.all(10),
    this.refreshInterval = const Duration(milliseconds: 500),
  });

  final BrightonVideoController controller;
  final bool visible;
  final Future<SpanCacheStats> Function()? cacheStatsLoader;
  final int? l2WarmSlotCount;
  final int? l1PrefetchedCount;
  final int? l1ActivePrefetchIndex;
  final bool isMemoryDegraded;
  final AlignmentGeometry alignment;
  final EdgeInsetsGeometry margin;
  final Duration refreshInterval;

  @override
  State<BrightonDiagnosticsOverlay> createState() =>
      _BrightonDiagnosticsOverlayState();
}

class _BrightonDiagnosticsOverlayState
    extends State<BrightonDiagnosticsOverlay> {
  Timer? _timer;
  SpanCacheStats? _cacheStats;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant BrightonDiagnosticsOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible ||
        oldWidget.refreshInterval != widget.refreshInterval ||
        oldWidget.cacheStatsLoader != widget.cacheStatsLoader) {
      _syncTimer();
    }
  }

  void _syncTimer() {
    _timer?.cancel();
    _timer = null;
    if (!widget.visible) return;
    unawaited(_refreshCacheStats());
    _timer = Timer.periodic(widget.refreshInterval, (_) {
      if (!mounted) return;
      if (widget.cacheStatsLoader != null) {
        unawaited(_refreshCacheStats());
      } else {
        setState(() {});
      }
    });
  }

  Future<void> _refreshCacheStats() async {
    final loader = widget.cacheStatsLoader;
    if (loader == null) return;
    try {
      final stats = await loader();
      if (mounted) setState(() => _cacheStats = stats);
    } catch (_) {
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static String _formatMs(Duration? duration) =>
      duration == null ? '--' : '${duration.inMilliseconds}ms';

  static String _formatMb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    final controller = widget.controller;
    return RepaintBoundary(
      child: IgnorePointer(
        child: Align(
          alignment: widget.alignment,
          child: Padding(
            padding: widget.margin,
            child: AnimatedBuilder(
              animation: controller,
              builder: (context, _) {
                final metrics = controller.metrics;
                final vp = controller.videoPlayerControllerOrNull;
                final size = vp?.value.size ?? Size.zero;
                final resolution = size.width > 0 && size.height > 0
                    ? '${size.width.round()}×${size.height.round()}'
                    : '--';
                final route = controller.resolvedPlaybackUri != null
                    ? (controller.isUsingLocalProxy ? 'PROXY' : 'DIRECT')
                    : switch (metrics.route) {
                        BrightonPlaybackRoute.proxy => 'PROXY',
                        BrightonPlaybackRoute.direct => 'DIRECT',
                        null => 'PENDING',
                      };
                final bufferAheadSec =
                    ((controller.bufferedDuration - controller.position)
                                .inMilliseconds
                                .clamp(0, 1 << 30) /
                            1000.0)
                        .toStringAsFixed(1);
                final ratioPct = (metrics.bufferingRatio * 100).toStringAsFixed(
                  1,
                );
                final disk = _cacheStats;

                return DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xCC0D1017),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: widget.isMemoryDegraded
                          ? const Color(0xAAFF9F0A)
                          : const Color(0x33FFFFFF),
                      width: 1,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: DefaultTextStyle(
                      style: const TextStyle(
                        color: Color(0xE6FFFFFF),
                        fontSize: 10.5,
                        height: 1.4,
                        fontFamily: 'monospace',
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '$route · ${controller.resolvedMediaFormat.label} · ${controller.cacheStateText}'
                            '${controller.activeQualityTrack != null ? ' · ${controller.activeQualityTrack!.label}' : ''}'
                            '${metrics.fallbackCount > 0 ? ' · FB:${metrics.fallbackCount}${metrics.lastFallbackReason != null ? '(${metrics.lastFallbackReason!.shortLabel})' : ''}' : ''}',
                            style: const TextStyle(
                              color: Color(0xFF64D2FF),
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            'TTFF ${_formatMs(metrics.ttff)} · Init ${_formatMs(metrics.initDuration)}',
                          ),
                          Text(
                            'Buf +${bufferAheadSec}s · Stalls ${metrics.bufferStallCount} ($ratioPct%)',
                          ),
                          Text(
                            '$resolution · ${controller.playbackSpeed.toStringAsFixed(2)}x · ${controller.videoFit.name}'
                            ' · StartPos:${!controller.isNativeStartPositionSupported
                                ? 'off'
                                : controller.nativeStartPositionApplied
                                ? 'native@${controller.nativeStartPositionTarget?.inMilliseconds ?? 0}ms✓'
                                : controller.nativeStartPositionTarget != null
                                ? 'native@${controller.nativeStartPositionTarget!.inMilliseconds}ms'
                                : 'native'}',
                          ),
                          if (disk != null)
                            Text(
                              'Disk ${_formatMb(disk.storedBytes)}/${_formatMb(disk.maxStorageBytes)} (${disk.entryCount} spans)',
                            ),
                          if (widget.l2WarmSlotCount != null ||
                              widget.l1PrefetchedCount != null)
                            Text(
                              'L2 ${widget.l2WarmSlotCount ?? 0} slots · '
                              'L1 ${widget.l1PrefetchedCount ?? 0} ready'
                              '${widget.l1ActivePrefetchIndex != null ? ' · #${widget.l1ActivePrefetchIndex! + 1}' : ''}'
                              '${widget.isMemoryDegraded ? ' · MEM_TRIM' : ''}',
                              style: TextStyle(
                                color: widget.isMemoryDegraded
                                    ? const Color(0xFFFF9F0A)
                                    : const Color(0xFF30D158),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
