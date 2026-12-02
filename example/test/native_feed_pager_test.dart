import 'package:brighton_video_player_example/native_feed_pager.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _samples = [
  VideoSample(id: 'a', title: 'Home A', url: 'https://example.com/a'),
  VideoSample(id: 'b', title: 'Home B', url: 'https://example.com/b'),
  VideoSample(id: 'c', title: 'Home C', url: 'https://example.com/c'),
];

void main() {
  testWidgets('released page snaps into place within 400ms', (tester) async {
    final controller = PageController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NativeFeedPager(
            samples: _samples,
            controller: controller,
            onSelected: (_) {},
            onDirection: (_) {},
          ),
        ),
      ),
    );
    final pager = find.byKey(const ValueKey('native-feed-pages'));
    await tester.drag(pager, Offset(0, -tester.getSize(pager).height * .8));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(controller.position.isScrollingNotifier.value, false);
    expect(controller.page, closeTo(1, .001));
  });

  testWidgets('video moves with its page before selection changes', (
    tester,
  ) async {
    final controller = PageController();
    addTearDown(controller.dispose);
    final selected = <int>[];
    final directions = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NativeFeedPager(
            samples: _samples,
            controller: controller,
            onSelected: selected.add,
            onDirection: directions.add,
            videoIndex: 0,
            video: const ColoredBox(
              key: ValueKey('texture'),
              color: Colors.blue,
            ),
          ),
        ),
      ),
    );
    final texture = find.byKey(const ValueKey('texture'));
    final start = tester.getTopLeft(texture);
    final gesture = await tester.startGesture(tester.getCenter(texture));
    await gesture.moveBy(const Offset(0, -140));
    await tester.pump();
    expect(tester.getTopLeft(texture).dy, lessThan(start.dy - 60));
    expect(selected, isEmpty);
    expect(directions, contains(1));
    await gesture.moveBy(const Offset(0, 120));
    await tester.pump();
    expect(directions, contains(-1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('texture')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'up and down select sources and mount one texture on its own page',
    (tester) async {
      final controller = PageController();
      addTearDown(controller.dispose);
      var selected = 0;
      late StateSetter rebuild;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (_, setState) {
              rebuild = setState;
              return Scaffold(
                body: NativeFeedPager(
                  samples: _samples,
                  controller: controller,
                  onSelected: (index) => rebuild(() => selected = index),
                  onDirection: (_) {},
                  videoIndex: selected,
                  video: const ColoredBox(
                    key: ValueKey('texture'),
                    color: Colors.blue,
                  ),
                ),
              );
            },
          ),
        ),
      );
      final pager = find.byKey(const ValueKey('native-feed-pages'));
      final height = tester.getSize(pager).height;
      for (final delta in [-height * .8, height * .8]) {
        await tester.drag(pager, Offset(0, delta));
        await tester.pumpAndSettle();
        expect(selected, delta < 0 ? 1 : 0);
        expect(find.byKey(const ValueKey('texture')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(ValueKey('native-feed-page-$selected')),
            matching: find.byKey(const ValueKey('texture')),
          ),
          findsOneWidget,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pending handoff keeps the previous texture on its resource page',
    (tester) async {
      final controller = PageController();
      addTearDown(controller.dispose);
      final selected = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NativeFeedPager(
              samples: _samples,
              controller: controller,
              onSelected: selected.add,
              onDirection: (_) {},
              videoIndex: 0,
              video: const ColoredBox(
                key: ValueKey('old-texture'),
                color: Colors.blue,
              ),
            ),
          ),
        ),
      );
      final pager = find.byKey(const ValueKey('native-feed-pages'));
      await tester.drag(pager, Offset(0, -tester.getSize(pager).height * .8));
      await tester.pumpAndSettle();
      expect(selected, [1]);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('native-feed-page-1')),
          matching: find.byKey(const ValueKey('old-texture')),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
