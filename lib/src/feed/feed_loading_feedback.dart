import 'dart:async';
import 'package:flutter/material.dart';
import 'feed_strings.dart';

/// A delayed hint avoids flashing text during a normal prepared handoff. The
/// native video stays mounted and painted: hiding it can deadlock its take ack.
class FeedLoadingFeedback extends StatefulWidget {
  const FeedLoadingFeedback({
    super.key,
    required this.loading,
    required this.hasVideo,
    this.buffering = false,
    this.strings = const BrightonFeedStrings(),
  });
  final BrightonFeedStrings strings;
  final bool loading, hasVideo, buffering;
  @override
  State<FeedLoadingFeedback> createState() => _FeedLoadingFeedbackState();
}

class _FeedLoadingFeedbackState extends State<FeedLoadingFeedback> {
  Timer? _timer;
  bool _longWait = false;
  @override
  void initState() {
    super.initState();
    _update();
  }

  @override
  void didUpdateWidget(covariant FeedLoadingFeedback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading != widget.loading) _update();
  }

  void _update() {
    _timer?.cancel();
    _longWait = false;
    if (widget.loading) {
      _timer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) setState(() => _longWait = true);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.loading) return const SizedBox.shrink();
    return SizedBox(
      height: 28,
      child: IgnorePointer(
        child: AnimatedOpacity(
          opacity: _longWait && (!widget.hasVideo || widget.buffering) ? 1 : 0,
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          child: Semantics(
            liveRegion: true,
            child: Text(
              widget.buffering
                  ? widget.strings.buffering
                  : widget.strings.preparing,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(
                  context,
                ).colorScheme.onSurface.withValues(alpha: .6),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// An indeterminate line communicates ongoing work, never a made-up percentage.
class FeedBufferTrack extends StatelessWidget {
  const FeedBufferTrack({super.key, this.label = '视频加载中'});
  final String label;
  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: TickerMode(
      enabled: !MediaQuery.disableAnimationsOf(context),
      child: LinearProgressIndicator(
        key: const ValueKey('brighton-feed-loading-track'),
        minHeight: 2,
        borderRadius: BorderRadius.circular(2),
        semanticsLabel: label,
      ),
    ),
  );
}
