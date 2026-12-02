import 'package:brighton_video_player/brighton_feed.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> mount(WidgetTester tester, double ratio, BoxFit fit) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 200,
            height: 400,
            child: BrightonFeedVideoLayout(
              aspectRatio: ratio,
              fit: fit,
              child: const ColoredBox(color: Color(0xff000000)),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('cover fills portrait viewport and clips landscape overflow', (
    tester,
  ) async {
    await mount(tester, 16 / 9, BoxFit.cover);
    final video = tester.getRect(find.byType(ColoredBox));
    expect(video.height, closeTo(400, .01));
    expect(video.width, greaterThan(200));
    expect(tester.getSize(find.byType(ClipRect)), const Size(200, 400));
    expect(tester.takeException(), isNull);
  });

  testWidgets('contain keeps the whole landscape image visible', (
    tester,
  ) async {
    await mount(tester, 16 / 9, BoxFit.contain);
    final video = tester.getRect(find.byType(ColoredBox));
    expect(video.width, closeTo(200, .01));
    expect(video.height, closeTo(112.5, .01));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'corrupt native aspect ratios fall back without layout failures',
    (tester) async {
      for (final ratio in [
        0.0,
        -1.0,
        double.nan,
        double.infinity,
        1e308,
        1e-308,
      ]) {
        await mount(tester, ratio, BoxFit.contain);
        final video = tester.getRect(find.byType(ColoredBox));
        expect(video.width, closeTo(200, .01));
        expect(video.height, closeTo(112.5, .01));
        expect(tester.takeException(), isNull);
      }
    },
  );
}
