import 'package:brighton_video_player_example/douyin_feed_demo_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  double spinnerOpacity(WidgetTester tester) =>
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;

  testWidgets(
    'foreground recovery keeps spinner hidden through 2s and reveals it if buffering persists past recovery delay',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DebouncedFeedLoadingSpinner(
              delay: feedRecoverySpinnerDelay,
              isRecovering: true,
            ),
          ),
        ),
      );
      expect(spinnerOpacity(tester), 0.0);

      await tester.pump(const Duration(milliseconds: 2000));
      expect(spinnerOpacity(tester), 0.0);

      await tester.pump(const Duration(milliseconds: 200));
      expect(spinnerOpacity(tester), 1.0);
    },
  );

  testWidgets(
    'pre-background spinner timer and visible state do not carry over into foreground recovery',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DebouncedFeedLoadingSpinner(
              key: ValueKey('item-7'),
              delay: feedInitialSpinnerDelay,
              isRecovering: false,
            ),
          ),
        ),
      );

      // Normal first-open spinner reveals after 250ms.
      await tester.pump(const Duration(milliseconds: 250));
      expect(spinnerOpacity(tester), 1.0);

      // App goes to background for 2.1s: timer is cancelled and spinner resets.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 2100));
      expect(spinnerOpacity(tester), 0.0);

      // App returns to foreground in recovery mode: spinner stays hidden for
      // the full fresh recovery window instead of flashing immediately.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DebouncedFeedLoadingSpinner(
              key: ValueKey('item-7'),
              delay: feedRecoverySpinnerDelay,
              isRecovering: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 1800));
      expect(spinnerOpacity(tester), 0.0);

      // Genuine sustained buffering past 2.2s still shows feedback.
      await tester.pump(const Duration(milliseconds: 450));
      expect(spinnerOpacity(tester), 1.0);
    },
  );

  testWidgets('normal first-open keeps 250ms debounce unchanged', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: DebouncedFeedLoadingSpinner(
            delay: feedInitialSpinnerDelay,
            isRecovering: false,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(spinnerOpacity(tester), 0.0);

    await tester.pump(const Duration(milliseconds: 60));
    expect(spinnerOpacity(tester), 1.0);
  });
}
