import 'dart:async';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'system_bridge_example.dart';

enum DemoPlayerSkin { modern, liquidGlass, streamingPro }

/// Animated 16:9 / 9:16 stage hosting [BrightonVideoPlayer] and optional demo
/// overlays inside the Studio showcase page.
class DemoHeroPlayerStage extends StatelessWidget {
  const DemoHeroPlayerStage({
    super.key,
    required this.session,
    required this.controller,
    required this.uiDelegate,
    required this.systemBridge,
    required this.portraitPreview,
    required this.hiddenForTransition,
    required this.posterUrl,
    required this.networkStatus,
    required this.onRetryNetwork,
    required this.subtitleTrack,
    required this.showSubtitles,
    required this.showDiagnostics,
    required this.cacheStatsLoader,
  });

  final int session;
  final BrightonVideoController controller;
  final BrightonVideoUiDelegate uiDelegate;
  final DemoSystemBridge systemBridge;
  final bool portraitPreview;
  final bool hiddenForTransition;
  final String? posterUrl;
  final BrightonNetworkStatus networkStatus;
  final VoidCallback onRetryNetwork;
  final BrightonSubtitleTrack subtitleTrack;
  final bool showSubtitles;
  final bool showDiagnostics;
  final Future<SpanCacheStats> Function()? cacheStatsLoader;

  @override
  Widget build(BuildContext context) {
    final player = hiddenForTransition
        ? const ColoredBox(color: Colors.black)
        : BrightonVideoPlayer(
            key: ValueKey(session),
            controller: controller,
            uiDelegate: uiDelegate,
            systemBridge: systemBridge,
            overlays: [
              PlayerNetworkStatusOverlay(
                controller: controller,
                status: networkStatus,
                blockOnCellular: true,
                onRetry: onRetryNetwork,
              ),
              BrightonSubtitleOverlay(
                controller: controller,
                track: subtitleTrack,
                visible: showSubtitles,
              ),
              BrightonDiagnosticsOverlay(
                controller: controller,
                visible: showDiagnostics,
                cacheStatsLoader: cacheStatsLoader,
              ),
            ],
            posterUrl: posterUrl,
            fit: BoxFit.contain,
            autoRotate: false,
            restoreOrientations: const [DeviceOrientation.portraitUp],
            fullscreenOrientations: portraitPreview
                ? const [DeviceOrientation.portraitUp]
                : const [
                    DeviceOrientation.landscapeLeft,
                    DeviceOrientation.landscapeRight,
                  ],
            showDebugInfo: false,
          );

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = portraitPreview
            ? constraints.loosen().constrainWidth(270)
            : constraints.maxWidth;
        final aspectRatio = portraitPreview ? 9 / 16 : 16 / 9;
        return Center(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
            width: width,
            height: width / aspectRatio,
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(18),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x55000000),
                  blurRadius: 24,
                  offset: Offset(0, 12),
                ),
              ],
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: const Color(0x1FFFFFFF)),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: player,
            ),
          ),
        );
      },
    );
  }
}
