import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'localized default errors and custom error builder retain retry',
    (tester) async {
      var retries = 0;
      Future<void> mount(ModernUIDelegate delegate) => tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) =>
                delegate.buildError(context, 'Safe error', () => retries++),
          ),
        ),
      );
      await mount(
        ModernUIDelegate(errorTitle: 'Playback failed', retryLabel: 'Retry'),
      );
      expect(find.text('Playback failed'), findsOneWidget);
      expect(find.text('视频加载失败'), findsNothing);
      await tester.tap(find.text('Retry'));
      expect(retries, 1);
      String? received;
      await mount(
        ModernUIDelegate(
          errorBuilder: (context, message, retry) {
            received = message;
            return TextButton(
              onPressed: retry,
              child: const Text('Custom retry'),
            );
          },
        ),
      );
      expect(received, 'Safe error');
      expect(find.text('Playback failed'), findsNothing);
      await tester.tap(find.text('Custom retry'));
      expect(retries, 2);
    },
  );
}
