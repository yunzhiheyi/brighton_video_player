import 'dart:async';

import 'package:brighton_video_player_example/native_feed_preload.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'same-direction scroll updates do not postpone or multiply preloads',
    (tester) async {
      final calls = <int>[];
      final preload = NativeFeedPreload(
        warm: (index) async {
          calls.add(index);
        },
        allowed: () => true,
        ready: () => false,
      );
      addTearDown(preload.dispose);
      preload.predict(1);
      await tester.pump(const Duration(milliseconds: 80));
      preload.predict(1);
      await tester.pump(const Duration(milliseconds: 40));
      expect(calls, [1]);
      for (var i = 0; i < 10; i++) {
        preload.predict(1);
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(calls, [1, 1, 1]);
    },
  );

  testWidgets(
    'both neighbours warm and the missing secondary is retried within budget',
    (tester) async {
      final calls = <int>[];
      var secondaryReady = false;
      final preload = NativeFeedPreload(
        warm: (index) async {
          calls.add(index);
        },
        allowed: () => true,
        ready: () => true,
        readyFor: (index) => index == 2 || secondaryReady,
        secondaryFor: (_) => 0,
      );
      addTearDown(preload.dispose);
      preload.predict(2);
      await tester.pump(const Duration(milliseconds: 120));
      expect(calls, [2, 0]);
      secondaryReady = true;
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 2));
      expect(calls, [2, 0, 2, 0]);
    },
  );

  testWidgets(
    'new selection cancels the old secondary before it acquires a slot',
    (tester) async {
      final calls = <int>[];
      final gate = Completer<void>();
      final preload = NativeFeedPreload(
        warm: (index) {
          calls.add(index);
          return gate.future;
        },
        allowed: () => true,
        ready: () => true,
        secondaryFor: (_) => 0,
      );
      addTearDown(preload.dispose);
      preload.predict(2);
      await tester.pump(const Duration(milliseconds: 120));
      preload.beginSelection(10);
      gate.complete();
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [2]);
    },
  );

  testWidgets('slow selection cannot be interrupted by scroll prediction', (
    tester,
  ) async {
    final calls = <int>[];
    final preload = NativeFeedPreload(
      warm: (index) async => calls.add(index),
      allowed: () => true,
      ready: () => true,
    );
    addTearDown(preload.dispose);
    preload.beginSelection(1);
    preload.predict(2);
    await tester.pump(const Duration(seconds: 2));
    expect(calls, isEmpty);
    preload.beginSelection(2);
    preload.selectionSettled(1, next: 2);
    await tester.pump(const Duration(seconds: 1));
    expect(calls, isEmpty);
    preload.selectionSettled(2, next: 3);
    await tester.pump(const Duration(milliseconds: 120));
    expect(calls, [3]);
  });

  testWidgets('current buffering gets bounded retries and ready stops them', (
    tester,
  ) async {
    final calls = <int>[];
    var ready = false;
    final preload = NativeFeedPreload(
      warm: (index) async => calls.add(index),
      allowed: () => true,
      ready: () => ready,
    );
    addTearDown(preload.dispose);
    preload.predict(1);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 500));
    ready = true;
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 2));
    expect(calls, [1, 1, 1]);
    ready = false;
    preload.predict(2);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(calls.where((index) => index == 2), hasLength(3));
  });

  testWidgets(
    'reversal cancellation pause and dispose cannot restart an old prediction',
    (tester) async {
      final calls = <int>[];
      final warming = Completer<void>();
      var allowed = true;
      final preload = NativeFeedPreload(
        warm: (index) {
          calls.add(index);
          return index == 1 ? warming.future : Future.value();
        },
        allowed: () => allowed,
        ready: () => false,
      );
      addTearDown(preload.dispose);
      preload.predict(1);
      await tester.pump(const Duration(milliseconds: 120));
      preload.predict(0);
      warming.complete();
      await tester.pump(const Duration(milliseconds: 120));
      allowed = false;
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [1, 0]);
      allowed = true;
      preload.predict(2);
      preload.dispose();
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [1, 0]);
    },
  );
}
