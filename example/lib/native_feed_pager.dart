import 'package:flutter/material.dart';

import 'video_samples.dart';

class _FeedPagePhysics extends PageScrollPhysics {
  const _FeedPagePhysics({super.parent});

  @override
  _FeedPagePhysics applyTo(ScrollPhysics? ancestor) =>
      _FeedPagePhysics(parent: buildParent(ancestor));

  @override
  SpringDescription get spring =>
      SpringDescription.withDampingRatio(mass: 0.5, stiffness: 600, ratio: 1);
}

/// The texture belongs to a page, so it moves with the finger during a drag.
/// Neighbours use posters; this widget never creates another video player.
class NativeFeedPager extends StatelessWidget {
  const NativeFeedPager({
    super.key,
    required this.samples,
    required this.controller,
    required this.onSelected,
    required this.onDirection,
    this.videoIndex,
    this.video,
    this.enabled = true,
  });

  final List<VideoSample> samples;
  final PageController controller;
  final ValueChanged<int> onSelected;
  final ValueChanged<int> onDirection;
  final int? videoIndex;
  final Widget? video;
  final bool enabled;

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: (note) {
          if (note is ScrollUpdateNotification &&
              note.dragDetails != null &&
              note.scrollDelta != 0) {
            onDirection((note.scrollDelta ?? 0) > 0 ? 1 : -1);
          }
          return false;
        },
        child: PageView.builder(
          key: const ValueKey('native-feed-pages'),
          controller: controller,
          scrollDirection: Axis.vertical,
          physics: enabled
              ? const _FeedPagePhysics()
              : const NeverScrollableScrollPhysics(),
          itemCount: samples.length,
          onPageChanged: onSelected,
          itemBuilder: (_, index) {
            final sample = samples[index];
            return ClipRect(
              key: ValueKey('native-feed-page-$index'),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: Colors.black),
                  if (index == videoIndex && video != null)
                    KeyedSubtree(
                      key: ValueKey('native-feed-video-$index'),
                      child: video!,
                    )
                  else if (sample.posterUrl != null)
                    Image.network(
                      sample.posterUrl!,
                      fit: BoxFit.contain,
                      excludeFromSemantics: true,
                      errorBuilder: (_, _, _) => const SizedBox.expand(),
                    ),
                  Positioned(
                    top: 72,
                    left: 16,
                    right: 16,
                    child: IgnorePointer(
                      child: Text(
                        '${index + 1}/${samples.length} · ${sample.title}',
                        key: ValueKey('native-feed-title-$index'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          shadows: [Shadow(blurRadius: 6)],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      );
}
