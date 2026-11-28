import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/main.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('sample and strategy changes release the previous session', (
    tester,
  ) async {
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
    await tester.pump();
    expect(created, hasLength(2));
    expect(created.first.isDisposed, isTrue);
    expect(strategies.last, BrightonPlaybackStrategy.directOnly);
    expect(created.last.sourceUrl, 'https://cdn.example/a.mp4');
    await tester.tap(find.byType(DropdownButtonFormField<int>));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('2. Home B').last);
    await tester.pump(const Duration(milliseconds: 350));
    expect(created, hasLength(3));
    expect(created[1].isDisposed, isTrue);
    expect(created.last.sourceUrl, 'https://cdn.example/b.mp4');
    await tester.scrollUntilVisible(find.text('Reopen same video'), 200);
    await tester.tap(find.text('Reopen same video'));
    await tester.pump();
    expect(created, hasLength(4));
    expect(created[2].isDisposed, isTrue);
    expect(created.last.sourceUrl, 'https://cdn.example/b.mp4');
    await tester.pumpWidget(const SizedBox());
    expect(created.every((controller) => controller.isDisposed), isTrue);
    expect(tester.takeException(), isNull);
  });
}

class _Controller extends BrightonVideoController {
  _Controller(String url) : super(sourceUrl: url);
  @override
  Future<void> initialize() async {}
}
