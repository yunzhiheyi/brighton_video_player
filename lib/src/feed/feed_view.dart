import 'dart:async';
import 'package:flutter/material.dart';
import '../ui/atoms/player_motion.dart' show formatPlayerDuration;
import 'feed_controller.dart';
import 'feed_playback.dart';
import 'feed_loading_feedback.dart';
import 'feed_strings.dart';

class _FeedPhysics extends PageScrollPhysics {
  const _FeedPhysics({super.parent});
  @override
  _FeedPhysics applyTo(ScrollPhysics? ancestor) =>
      _FeedPhysics(parent: buildParent(ancestor));
  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    // A large tail bounce consumes the next downward drag before the pager
    // can reach the previous video. Keep the tail fixed; report overscroll to
    // the API check gesture. The top retains pull-to-refresh physics.
    if (value > position.maxScrollExtent && value > position.pixels) {
      return value -
          (position.pixels > position.maxScrollExtent
              ? position.pixels
              : position.maxScrollExtent);
    }
    return super.applyBoundaryConditions(position, value);
  }

  @override
  SpringDescription get spring =>
      SpringDescription.withDampingRatio(mass: .5, stiffness: 600, ratio: 1);
}

typedef BrightonFeedOverlayBuilder<T> =
    Widget Function(BuildContext context, T item, int index);

/// A failed resource release has no safe in-place retry; reopen the route.
enum BrightonFeedErrorKind { release, refresh, playback, pagination }

/// Build host error UI using the supplied action. [retry] is null for release
/// failures. Raw transport errors and credentials are not passed to this UI.
typedef BrightonFeedErrorBuilder =
    Widget Function(
      BuildContext context,
      BrightonFeedErrorKind kind,
      VoidCallback? retry,
    );

/// Business overlays are CHILDREN of each page, so vertical drag arbitration
/// still includes the pager. A full-screen sibling overlay would block paging.
class BrightonFeedView<T> extends StatefulWidget {
  const BrightonFeedView({
    super.key,
    required this.controller,
    required this.overlayBuilder,
    this.posterBuilder,
    this.strings = const BrightonFeedStrings(),
    this.errorBuilder,
    this.closeControllerOnDispose = true,
  });
  final BrightonFeedController<T> controller;
  final BrightonFeedOverlayBuilder<T> overlayBuilder;
  final BrightonFeedStrings strings;
  final BrightonFeedErrorBuilder? errorBuilder;
  final Widget Function(BuildContext context, T item)? posterBuilder;
  final bool closeControllerOnDispose;
  @override
  State<BrightonFeedView<T>> createState() => _BrightonFeedViewState<T>();
}

class _BrightonFeedViewState<T> extends State<BrightonFeedView<T>>
    with WidgetsBindingObserver {
  late PageController _pages;
  bool _scrubbing = false, _refreshGesture = false;
  bool _tailGesture = false, _tailRequested = false;
  double _tailPull = 0;
  int? _scrubRevision;
  Object? _replacementError;
  int _navigation = 0;
  BrightonFeedController<T> get feed => widget.controller;
  @override
  void initState() {
    super.initState();
    _pages = PageController(initialPage: feed.index);
    _navigation = feed.navigationRevision;
    WidgetsBinding.instance.addObserver(this);
    feed.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(feed.initialize());
    });
  }

  @override
  void didUpdateWidget(covariant BrightonFeedView<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, feed)) {
      oldWidget.controller.removeListener(_changed);
      feed.addListener(_changed);
      _navigation = -1;
      _scrubbing = false;
      _replacementError = null;
      final next = feed;
      Future<void>.microtask(oldWidget.controller.close)
          .then((_) {
            if (mounted && identical(widget.controller, next)) {
              unawaited(next.initialize());
            }
          })
          .catchError((Object error) {
            if (mounted && identical(widget.controller, next)) {
              setState(() => _replacementError = error);
            }
          });
      _changed();
    }
  }

  void _changed() {
    if (!mounted) return;
    if (_scrubbing &&
        (_scrubRevision != feed.interactionRevision || feed.closed)) {
      _scrubbing = false;
    }
    if (_navigation != feed.navigationRevision) {
      _navigation = feed.navigationRevision;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pages.hasClients && feed.items.isNotEmpty) {
          _pages.jumpToPage(feed.index);
        }
      });
    }
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(feed.foreground());
    } else {
      _scrubbing = false;
      unawaited(feed.suspend());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    feed.removeListener(_changed);
    _pages.dispose();
    final old = feed;
    if (widget.closeControllerOnDispose) {
      Future<void>.microtask(old.close).ignore();
    } else {
      Future<void>.microtask(old.suspend).ignore();
    }
    super.dispose();
  }

  Widget _error(
    BuildContext context,
    BrightonFeedErrorKind kind,
    VoidCallback? retry,
    Widget fallback,
  ) => widget.errorBuilder?.call(context, kind, retry) ?? fallback;

  @override
  Widget build(BuildContext context) {
    final strings = widget.strings;
    if (_replacementError != null) {
      return _error(
        context,
        BrightonFeedErrorKind.release,
        null,
        Center(child: Text(strings.releaseFailed)),
      );
    }
    final items = feed.items;
    final view = items.isEmpty
        ? ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              SizedBox(
                height: MediaQuery.sizeOf(context).height * .6,
                child: Center(
                  child: feed.refreshing
                      ? const CircularProgressIndicator()
                      : feed.refreshError == null
                      ? TextButton(
                          onPressed: feed.refresh,
                          child: Text(strings.empty),
                        )
                      : _error(
                          context,
                          BrightonFeedErrorKind.refresh,
                          feed.refresh,
                          TextButton(
                            onPressed: feed.refresh,
                            child: Text(strings.refreshFailed),
                          ),
                        ),
                ),
              ),
            ],
          )
        : NotificationListener<ScrollNotification>(
            onNotification: (note) {
              if (!_scrubbing &&
                  note.depth == 0 &&
                  note is ScrollUpdateNotification &&
                  note.dragDetails != null &&
                  note.scrollDelta != 0) {
                feed.direction((note.scrollDelta ?? 0) > 0 ? 1 : -1);
              }
              if (note.depth == 0 && note.metrics.axis == Axis.vertical) {
                if (note is ScrollStartNotification) {
                  final tailSlack = note.metrics.viewportDimension * 0.25;
                  _tailGesture =
                      !_scrubbing &&
                      note.dragDetails != null &&
                      feed.index == items.length - 1 &&
                      note.metrics.extentAfter <=
                          (tailSlack > 1.0 ? tailSlack : 1.0);
                  _tailRequested = false;
                  _tailPull = 0;
                }
                if (_tailGesture &&
                    !_tailRequested &&
                    !feed.closed &&
                    feed.index == items.length - 1) {
                  if (note is OverscrollNotification &&
                      note.dragDetails != null &&
                      note.overscroll > 0) {
                    _tailPull += note.overscroll;
                  } else if (note is ScrollUpdateNotification &&
                      note.dragDetails != null) {
                    final pull =
                        note.metrics.pixels - note.metrics.maxScrollExtent;
                    if (pull > _tailPull) _tailPull = pull;
                  }
                  if (_tailPull >= 48) {
                    _tailRequested = true;
                    unawaited(feed.checkTail());
                  }
                }
                if (note is ScrollEndNotification) _tailGesture = false;
              }
              return false;
            },
            child: PageView.builder(
              key: const ValueKey('brighton-feed-pages'),
              controller: _pages,
              scrollDirection: Axis.vertical,
              physics: (_scrubbing || feed.closed)
                  ? const NeverScrollableScrollPhysics()
                  : const _FeedPhysics(parent: AlwaysScrollableScrollPhysics()),
              itemCount: items.length,
              onPageChanged: (index) {
                setState(() => _scrubbing = false);
                unawaited(feed.select(index));
              },
              itemBuilder: (context, index) {
                final item = items[index];
                final id = feed.itemId(item);
                final displaysVideo = feed.playback.displayedItemId == id;
                return ClipRect(
                  key: ValueKey(id),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const ColoredBox(color: Colors.black),
                      if (displaysVideo)
                        KeyedSubtree(
                          key: ValueKey('brighton-feed-video-$index'),
                          child: feed.playback.buildVideo(context),
                        )
                      else if (widget.posterBuilder != null)
                        widget.posterBuilder!(context, item),
                      widget.overlayBuilder(context, item, index),
                      if (index == feed.index)
                        Positioned(
                          left: 12,
                          right: 12,
                          bottom: 0,
                          child: SafeArea(
                            top: false,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (feed.playbackError != null)
                                  _error(
                                    context,
                                    BrightonFeedErrorKind.playback,
                                    () => feed.select(index, force: true),
                                    TextButton.icon(
                                      onPressed: () =>
                                          feed.select(index, force: true),
                                      icon: const Icon(
                                        Icons.refresh_rounded,
                                        size: 18,
                                      ),
                                      label: Text(strings.playbackFailed),
                                    ),
                                  )
                                else if (feed.pageError != null &&
                                    index == items.length - 1)
                                  _error(
                                    context,
                                    BrightonFeedErrorKind.pagination,
                                    feed.checkTail,
                                    TextButton(
                                      onPressed: feed.checkTail,
                                      child: Text(strings.pageFailed),
                                    ),
                                  )
                                else if (feed.loadingMore &&
                                    index == items.length - 1)
                                  Padding(
                                    padding: EdgeInsets.only(bottom: 8),
                                    child: Text(
                                      feed.checkingTail
                                          ? strings.checking
                                          : strings.loadingNext,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: Colors.white70,
                                      ),
                                    ),
                                  )
                                else if (!feed.hasMore &&
                                    index == items.length - 1)
                                  Padding(
                                    padding: EdgeInsets.only(bottom: 8),
                                    child: Text(
                                      feed.tailChecked
                                          ? strings.noMore
                                          : strings.checkForMore,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: Colors.white70,
                                      ),
                                    ),
                                  ),
                                ValueListenableBuilder<BrightonFeedProgress>(
                                  valueListenable: feed.playback.progress,
                                  builder: (_, progress, _) =>
                                      FeedLoadingFeedback(
                                        key: ValueKey('loading-$id'),
                                        strings: strings,
                                        loading:
                                            feed.playbackError == null &&
                                            (feed.switching ||
                                                (progress.itemId == id &&
                                                    progress.buffering &&
                                                    feed
                                                        .playback
                                                        .playingIntent)),
                                        hasVideo: displaysVideo,
                                        buffering:
                                            !feed.switching &&
                                            progress.buffering,
                                      ),
                                ),
                                _FeedSeekBar(
                                  key: ValueKey('seek-$id'),
                                  strings: strings,
                                  itemId: id,
                                  feed: feed,
                                  onScrub: (active) {
                                    if (mounted) {
                                      setState(() {
                                        _scrubbing = active;
                                        _scrubRevision = active
                                            ? feed.interactionRevision
                                            : null;
                                      });
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          );
    return RefreshIndicator(
      onRefresh: feed.refresh,
      notificationPredicate: (note) {
        if (note.depth != 0 || note.metrics.axis != Axis.vertical) return false;
        if (note is ScrollStartNotification) {
          _refreshGesture =
              !_scrubbing &&
              feed.index == 0 &&
              note.dragDetails != null &&
              note.metrics.extentBefore <= 1.0;
        }
        // Once admitted, forward the whole gesture including ScrollEnd even
        // after onPageChanged. Filtering its end leaves RefreshIndicator armed
        // and can refresh unexpectedly when returning to the first video.
        final admitted = _refreshGesture;
        if (note is ScrollEndNotification) _refreshGesture = false;
        return admitted;
      },
      child: view,
    );
  }
}

class _FeedSeekBar<T> extends StatefulWidget {
  const _FeedSeekBar({
    super.key,
    required this.itemId,
    required this.feed,
    required this.onScrub,
    required this.strings,
  });
  final String itemId;
  final BrightonFeedController<T> feed;
  final ValueChanged<bool> onScrub;
  final BrightonFeedStrings strings;
  @override
  State<_FeedSeekBar<T>> createState() => _FeedSeekBarState<T>();
}

class _FeedSeekBarState<T> extends State<_FeedSeekBar<T>> {
  double? _preview;
  bool _dragged = false;
  int _gesture = 0;
  int? _revision;
  String _time(Duration value) => formatPlayerDuration(value);
  @override
  Widget build(
    BuildContext context,
  ) => ValueListenableBuilder<BrightonFeedProgress>(
    valueListenable: widget.feed.playback.progress,
    builder: (context, progress, _) {
      if (_revision != null && _revision != widget.feed.interactionRevision) {
        _preview = null;
        _revision = null;
      }
      final enabled =
          widget.feed.canSeek &&
          progress.itemId == widget.itemId &&
          progress.duration > Duration.zero;
      final loading =
          widget.feed.switching ||
          (progress.itemId == widget.itemId &&
              progress.buffering &&
              widget.feed.playback.playingIntent);
      final duration = progress.duration.inMilliseconds.toDouble();
      final value = (_preview ?? progress.position.inMilliseconds.toDouble())
          .clamp(0.0, duration > 0 ? duration : 1.0);
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_preview != null)
            IgnorePointer(
              child: Text(
                '${_time(Duration(milliseconds: value.round()))} / ${_time(progress.duration)}',
                style: const TextStyle(color: Colors.white),
              ),
            ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: _preview == null ? 2 : 4,
              thumbShape: RoundSliderThumbShape(
                enabledThumbRadius: _preview == null ? 3 : 7,
              ),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Opacity(
                  opacity: loading && _preview == null ? 0 : 1,
                  child: Slider(
                    key: const ValueKey('brighton-feed-progress'),
                    allowedInteraction: SliderInteraction.slideOnly,
                    min: 0,
                    max: duration > 0 ? duration : 1,
                    value: value,
                    onChanged: enabled
                        ? (value) {
                            if (!_dragged) widget.onScrub(true);
                            setState(() {
                              _dragged = true;
                              _preview = value;
                            });
                          }
                        : null,
                    onChangeStart: enabled
                        ? (_) {
                            ++_gesture;
                            _dragged = false;
                            _revision = widget.feed.interactionRevision;
                          }
                        : null,
                    onChangeEnd: enabled
                        ? (value) async {
                            final gesture = _gesture;
                            final current = widget.feed.currentItem;
                            final sameItem =
                                _dragged &&
                                current != null &&
                                widget.feed.itemId(current) == widget.itemId &&
                                _revision == widget.feed.interactionRevision &&
                                widget.feed.canSeek;
                            widget.onScrub(false);
                            if (sameItem) {
                              await widget.feed.seek(
                                Duration(milliseconds: value.round()),
                              );
                            }
                            if (mounted && gesture == _gesture) {
                              setState(() => _preview = null);
                            }
                          }
                        : null,
                  ),
                ),
                if (loading && _preview == null)
                  Positioned(
                    left: 24,
                    right: 24,
                    child: IgnorePointer(
                      child: FeedBufferTrack(
                        label: widget.strings.loadingLabel,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    },
  );
}
