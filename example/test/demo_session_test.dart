import 'dart:async';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/main.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 1));
    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
  }
  await tester.pump();
}

void main() {
  testWidgets('aspect preview animates both dimensions on the same player', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(376, 830);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(
          controllerFactory: (sample, _) => _Controller(sample.url),
        ),
      ),
    );
    final player = find.byType(BrightonVideoPlayer);
    final toggle = find.byTooltip('Toggle 16:9 / 9:16');
    final controller = tester.widget<BrightonVideoPlayer>(player).controller;
    final wide = tester.getSize(player);
    const tall = Size(270, 480);
    expect(wide.aspectRatio, closeTo(16 / 9, 0.001));

    for (final (start, end) in [(wide, tall), (tall, wide)]) {
      await tester.tap(toggle);
      await tester.pump();
      expect(tester.getSize(player), start);
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      final intermediate = tester.getSize(player);
      expect(intermediate.width, inExclusiveRange(tall.width, wide.width));
      expect(intermediate.height, inExclusiveRange(wide.height, tall.height));
      await tester.pump(const Duration(milliseconds: 160));
      expect(tester.getSize(player), end);
      expect(
        tester.widget<BrightonVideoPlayer>(player).controller,
        same(controller),
      );
    }

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Chinese demo controls fit on a narrow phone', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(314, 700);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(
          controllerFactory: (sample, _) => _Controller(sample.url),
        ),
      ),
    );
    await tester.tap(find.text('中文'));
    await _settle(tester);
    await tester.scrollUntilVisible(find.text('Streaming'), 150);
    await tester.tap(find.text('Streaming'));
    await _settle(tester);
    await tester.scrollUntilVisible(find.byType(BrightonVideoPlayer), -150);
    expect(
      tester
          .widget<BrightonVideoPlayer>(find.byType(BrightonVideoPlayer))
          .uiDelegate,
      isA<StreamingProUIDelegate>(),
    );
    await tester.scrollUntilVisible(find.textContaining('音频焦点 '), 150);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('sample and strategy changes release the previous session', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(430, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final created = <_Controller>[];
    final strategies = <BrightonPlaybackStrategy>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(
          samples: const [
            VideoSample(
              id: 'a',
              title: 'Home A',
              url: 'https://cdn.example/a.mp4',
            ),
            VideoSample(
              id: 'b',
              title: 'Home B',
              url: 'https://cdn.example/b.mp4',
            ),
          ],
          controllerFactory: (sample, strategy) {
            strategies.add(strategy);
            final controller = _Controller(sample.url);
            created.add(controller);
            return controller;
          },
        ),
      ),
    );
    await tester.pump();
    expect(created, hasLength(1));
    await tester.tap(find.text('Direct'));
    await _settle(tester);
    expect(created, hasLength(2));
    expect(created.first.isDisposed, isTrue);
    expect(strategies.last, BrightonPlaybackStrategy.directOnly);
    expect(created.last.sourceUrl, 'https://cdn.example/a.mp4');
    await tester.tap(find.byType(DropdownButtonFormField<int>));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('2. Home B').last);
    await tester.pump(const Duration(milliseconds: 350));
    await _settle(tester);
    expect(created, hasLength(3));
    expect(created[1].isDisposed, isTrue);
    expect(created.last.sourceUrl, 'https://cdn.example/b.mp4');
    await tester.scrollUntilVisible(find.text('Reopen (Resume)'), 200);
    await tester.tap(find.text('Reopen (Resume)'));
    await _settle(tester);
    expect(created, hasLength(4));
    expect(created[2].isDisposed, isTrue);
    expect(created.last.sourceUrl, 'https://cdn.example/b.mp4');
    await tester.pumpWidget(const SizedBox());
    expect(created.every((controller) => controller.isDisposed), isTrue);
    expect(tester.takeException(), isNull);
  });

  for (final result in ['released', 'failed', 'timeout', 'unmounted']) {
    testWidgets('replacement waits for native release: $result', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(430, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final gate = Completer<void>();
      final created = <_Controller>[];
      await tester.pumpWidget(
        MaterialApp(
          home: DemoPage(
            releaseTimeout: const Duration(milliseconds: 100),
            samples: const [
              VideoSample(
                id: 'a',
                title: 'A',
                url: 'https://cdn.example/a.mp4',
              ),
            ],
            controllerFactory: (sample, strategy) {
              final controller = _Controller(
                sample.url,
                release: created.isEmpty ? gate.future : null,
              );
              created.add(controller);
              return controller;
            },
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Direct'));
      await _settle(tester);
      expect(created, hasLength(1));
      expect(created.single.isDisposed, isTrue);
      if (result == 'unmounted') {
        await tester.pumpWidget(const SizedBox());
        gate.complete();
      } else if (result == 'failed') {
        gate.completeError(StateError('release failed'));
      } else if (result == 'timeout') {
        await tester.pump(const Duration(milliseconds: 101));
        gate.complete();
      } else {
        gate.complete();
      }
      await _settle(tester);
      expect(created, hasLength(result == 'released' ? 2 : 1));
      if (result == 'failed' || result == 'timeout') {
        expect(find.textContaining('Player release failed.'), findsOneWidget);
        // A late completion after timeout cannot resurrect playback.
        await tester.tap(find.text('Direct'));
        await _settle(tester);
        expect(created, hasLength(1));
      }
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  }
}

class _Controller extends BrightonVideoController {
  _Controller(String url, {this.release}) : super(sourceUrl: url);
  final Future<void>? release;
  @override
  Future<void> close() async {
    await super.close();
    await release;
  }

  @override
  Future<void> initialize() async {}
}
