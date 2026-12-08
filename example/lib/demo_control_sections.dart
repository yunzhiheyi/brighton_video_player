import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';

import 'demo_l10n.dart';
import 'demo_stage_section.dart';
import 'studio_widgets.dart';
import 'system_bridge_example.dart';
import 'video_samples.dart';

/// Section 1: Sample selector and Feed route launchers.
class DemoMediaFeedSection extends StatelessWidget {
  const DemoMediaFeedSection({
    super.key,
    required this.l10n,
    required this.samples,
    required this.sampleIndex,
    required this.busy,
    required this.onSelectSample,
    required this.onOpenFeed,
  });

  final DemoL10n l10n;
  final List<VideoSample> samples;
  final int sampleIndex;
  final bool busy;
  final ValueChanged<int> onSelectSample;
  final void Function({
    bool douyinFeed,
    bool nativeCache,
    bool iosRanges,
    bool nativeFeed,
    bool androidFeed,
  })
  onOpenFeed;

  @override
  Widget build(BuildContext context) {
    return StudioSectionCard(
      title: l10n.sectionMediaAndFeed,
      icon: Icons.video_collection_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<int>(
            key: ValueKey('sample-$sampleIndex'),
            initialValue: sampleIndex,
            isExpanded: true,
            dropdownColor: const Color(0xFF1A202C),
            decoration: InputDecoration(
              labelText: l10n.videoSampleLabel,
              isDense: true,
              filled: true,
              fillColor: const Color(0xFF0E1118),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Color(0x1FFFFFFF)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Color(0x1FFFFFFF)),
              ),
            ),
            items: [
              for (var i = 0; i < samples.length; i++)
                DropdownMenuItem(
                  value: i,
                  child: Text(
                    '${i + 1}. ${samples[i].title}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13.5),
                  ),
                ),
            ],
            onChanged: busy
                ? null
                : (index) {
                    if (index != null && index != sampleIndex) {
                      onSelectSample(index);
                    }
                  },
          ),
          const SizedBox(height: 12),
          InkWell(
            onTap: busy ? null : () => onOpenFeed(douyinFeed: true),
            borderRadius: BorderRadius.circular(14),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                gradient: const LinearGradient(
                  colors: [Color(0xFF0EA5E9), Color(0xFF6366F1)],
                ),
              ),
              child: Row(
                children: [
                  const Icon(Icons.bolt_rounded, color: Colors.white, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.shortVideoFeedTitle,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l10n.shortVideoFeedSubtitle,
                          style: const TextStyle(
                            color: Color(0xD9FFFFFF),
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Icon(
                    Icons.arrow_forward_ios_rounded,
                    color: Colors.white,
                    size: 14,
                  ),
                ],
              ),
            ),
          ),
          if ((Platform.isAndroid &&
                  (const bool.fromEnvironment('NATIVE_SHARED_CACHE') ||
                      const bool.fromEnvironment('ANDROID_NATIVE_FEED'))) ||
              (Platform.isIOS &&
                  (const bool.fromEnvironment('IOS_RANGE_PREROLL') ||
                      const bool.fromEnvironment('IOS_NATIVE_FEED')))) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (Platform.isAndroid &&
                    const bool.fromEnvironment('NATIVE_SHARED_CACHE'))
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => onOpenFeed(nativeCache: true),
                    child: const Text('Android Shared Cache'),
                  ),
                if (Platform.isIOS &&
                    const bool.fromEnvironment('IOS_RANGE_PREROLL'))
                  OutlinedButton(
                    onPressed: busy ? null : () => onOpenFeed(iosRanges: true),
                    child: const Text('iOS Range Preroll'),
                  ),
                if (Platform.isIOS &&
                    const bool.fromEnvironment('IOS_NATIVE_FEED'))
                  OutlinedButton(
                    onPressed: busy ? null : () => onOpenFeed(nativeFeed: true),
                    child: const Text('iOS Native Feed'),
                  ),
                if (Platform.isAndroid &&
                    const bool.fromEnvironment('ANDROID_NATIVE_FEED'))
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => onOpenFeed(androidFeed: true),
                    child: const Text('Android Native Feed'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Section 2: Player skin selector, playback strategy route, and Range proxy switch.
class DemoAppearanceRouteSection extends StatelessWidget {
  const DemoAppearanceRouteSection({
    super.key,
    required this.l10n,
    required this.skin,
    required this.strategy,
    required this.rangeMode,
    required this.busy,
    required this.onSelectSkin,
    required this.onSelectStrategy,
    required this.onToggleRangeMode,
  });

  final DemoL10n l10n;
  final DemoPlayerSkin skin;
  final BrightonPlaybackStrategy strategy;
  final bool rangeMode;
  final bool busy;
  final ValueChanged<DemoPlayerSkin> onSelectSkin;
  final ValueChanged<BrightonPlaybackStrategy> onSelectStrategy;
  final ValueChanged<bool> onToggleRangeMode;

  @override
  Widget build(BuildContext context) {
    return StudioSectionCard(
      title: l10n.sectionAppearanceAndRoute,
      icon: Icons.tune_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StudioFieldCaption(l10n.skinLabel),
          const SizedBox(height: 6),
          SegmentedButton<DemoPlayerSkin>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(
                value: DemoPlayerSkin.modern,
                label: Text('Modern'),
              ),
              ButtonSegment(
                value: DemoPlayerSkin.liquidGlass,
                label: Text('LiquidGlass'),
              ),
              ButtonSegment(
                value: DemoPlayerSkin.streamingPro,
                label: Text('Streaming'),
              ),
            ],
            selected: {skin},
            onSelectionChanged: (selected) => onSelectSkin(selected.single),
          ),
          const SizedBox(height: 14),
          StudioFieldCaption(l10n.routeLabel),
          const SizedBox(height: 6),
          SegmentedButton<BrightonPlaybackStrategy>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(
                value: BrightonPlaybackStrategy.auto,
                label: Text(l10n.routeAuto),
              ),
              ButtonSegment(
                value: BrightonPlaybackStrategy.directOnly,
                label: Text(l10n.routeDirect),
              ),
              ButtonSegment(
                value: BrightonPlaybackStrategy.proxyPreferred,
                label: Text(
                  rangeMode ? l10n.routeRangeProxy : l10n.routeLegacyProxy,
                ),
              ),
            ],
            selected: {strategy},
            onSelectionChanged: busy
                ? null
                : (selected) => onSelectStrategy(selected.single),
          ),
          const SizedBox(height: 10),
          Material(
            color: const Color(0xFF0E1118),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: Color(0x14FFFFFF)),
            ),
            child: SwitchListTile(
              dense: true,
              title: Text(
                l10n.rangeProxyTitle,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                l10n.rangeProxySubtitle,
                style: const TextStyle(fontSize: 11.5, color: Colors.white60),
              ),
              value: rangeMode,
              onChanged: busy ? null : onToggleRangeMode,
            ),
          ),
        ],
      ),
    );
  }
}

/// Section 3: Cache controls, resume history reset, and network simulator.
class DemoCacheNetworkSection extends StatelessWidget {
  const DemoCacheNetworkSection({
    super.key,
    required this.l10n,
    required this.busy,
    required this.networkStatus,
    required this.onReopenResume,
    required this.onClearResume,
    required this.onPreCache,
    required this.onDownloadInBackground,
    required this.onRemoveCache,
    required this.onSelectNetworkStatus,
  });

  final DemoL10n l10n;
  final bool busy;
  final BrightonNetworkStatus networkStatus;
  final VoidCallback onReopenResume;
  final VoidCallback onClearResume;
  final VoidCallback onPreCache;
  final VoidCallback onDownloadInBackground;
  final VoidCallback onRemoveCache;
  final ValueChanged<BrightonNetworkStatus> onSelectNetworkStatus;

  @override
  Widget build(BuildContext context) {
    return StudioSectionCard(
      title: l10n.sectionCacheAndTools,
      icon: Icons.storage_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: busy ? null : onReopenResume,
                icon: const Icon(Icons.replay_rounded, size: 16),
                label: Text(l10n.reopenResume),
              ),
              OutlinedButton(
                onPressed: busy ? null : onClearResume,
                child: Text(l10n.clearResume),
              ),
              FilledButton.tonal(
                onPressed: busy ? null : onPreCache,
                child: Text(l10n.preCache),
              ),
              OutlinedButton(
                onPressed: busy ? null : onDownloadInBackground,
                child: Text(l10n.fullDownload),
              ),
              OutlinedButton(
                onPressed: busy ? null : onRemoveCache,
                child: Text(l10n.removeCache),
              ),
            ],
          ),
          const SizedBox(height: 14),
          StudioFieldCaption(l10n.networkSimulatorLabel),
          const SizedBox(height: 6),
          SegmentedButton<BrightonNetworkStatus>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(
                value: BrightonNetworkStatus.normal,
                label: Text(l10n.netNormal),
              ),
              ButtonSegment(
                value: BrightonNetworkStatus.weak,
                label: Text(l10n.netWeak),
              ),
              ButtonSegment(
                value: BrightonNetworkStatus.offline,
                label: Text(l10n.netOffline),
              ),
              ButtonSegment(
                value: BrightonNetworkStatus.cellular,
                label: Text(l10n.netCellular),
              ),
            ],
            selected: {networkStatus},
            onSelectionChanged: (selected) =>
                onSelectNetworkStatus(selected.single),
          ),
        ],
      ),
    );
  }
}

/// Section 4: Telemetry counters, SystemBridge state, error readout, and events log.
class DemoTelemetrySection extends StatelessWidget {
  const DemoTelemetrySection({
    super.key,
    required this.l10n,
    required this.controller,
    required this.systemBridge,
    required this.events,
  });

  final DemoL10n l10n;
  final BrightonVideoController controller;
  final DemoSystemBridge systemBridge;
  final List<BrightonPlaybackEvent> events;

  @override
  Widget build(BuildContext context) {
    final metrics = controller.metrics;
    return StudioSectionCard(
      title: l10n.sectionTelemetry,
      icon: Icons.monitor_heart_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: StudioMetricTile(
                  label: l10n.metricTtff,
                  value: metrics.ttff == null
                      ? '--'
                      : '${metrics.ttff!.inMilliseconds}ms',
                  accent: const Color(0xFF38BDF8),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: StudioMetricTile(
                  label: l10n.metricRoute,
                  value:
                      '${controller.resolvedPlaybackUri != null ? (controller.isUsingLocalProxy ? "PROXY" : "DIRECT") : (metrics.route == BrightonPlaybackRoute.proxy ? "PROXY" : (metrics.route == BrightonPlaybackRoute.direct ? "DIRECT" : "PENDING"))} · ${controller.resolvedMediaFormat.label}',
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: StudioMetricTile(
                  label: l10n.metricCache,
                  value: controller.cacheStateText,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: StudioMetricTile(
                  label: l10n.metricStalls,
                  value:
                      '${metrics.bufferStallCount} (${(metrics.bufferingRatio * 100).toStringAsFixed(0)}%)',
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ValueListenableBuilder<DemoSystemBridgeState>(
            valueListenable: systemBridge.state,
            builder: (_, bridgeState, _) => Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF0E1118),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0x14FFFFFF)),
              ),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 8,
                runSpacing: 6,
                children: [
                  StudioBridgeBadge(
                    icon: Icons.brightness_6_outlined,
                    label:
                        '${l10n.bridgeBrightness} ${(bridgeState.brightness * 100).round()}%',
                  ),
                  StudioBridgeBadge(
                    icon: Icons.volume_up_outlined,
                    label:
                        '${l10n.bridgeVolume} ${(bridgeState.systemVolume * 100).round()}%',
                  ),
                  StudioBridgeBadge(
                    icon: Icons.light_mode_outlined,
                    label:
                        '${l10n.bridgeKeepAwake} ${bridgeState.keepScreenOn ? l10n.onLabel : l10n.offLabel}',
                    active: bridgeState.keepScreenOn,
                  ),
                  StudioBridgeBadge(
                    icon: Icons.graphic_eq_rounded,
                    label:
                        '${l10n.bridgeAudioFocus} ${bridgeState.hasAudioFocus ? l10n.onLabel : l10n.offLabel}',
                    active: bridgeState.hasAudioFocus,
                  ),
                ],
              ),
            ),
          ),
          if (controller.hasError) ...[
            const SizedBox(height: 10),
            Text(
              controller.technicalErrorMessage,
              style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12),
            ),
          ],
          const SizedBox(height: 6),
          Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              dense: true,
              title: Text(
                '${l10n.eventsTitle} (${events.length})',
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white70,
                ),
              ),
              children: [
                if (events.isEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      l10n.eventsEmpty,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white54,
                      ),
                    ),
                  )
                else
                  for (final event in events.reversed.take(12))
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          '${event.elapsed.inMilliseconds}ms · ${event.type.name}'
                          '${event.operationId == null ? "" : " #${event.operationId}"}',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontFamily: 'monospace',
                            color: Colors.white70,
                          ),
                        ),
                      ),
                    ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
