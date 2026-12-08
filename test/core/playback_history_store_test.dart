import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MemoryPlaybackHistoryStore', () {
    test(
      'evicts least-recently-used entries when exceeding maxEntries',
      () async {
        final store = MemoryPlaybackHistoryStore(maxEntries: 2);
        await store.writePosition('a', const Duration(seconds: 10));
        await store.writePosition('b', const Duration(seconds: 20));
        // Touch 'a' so 'b' becomes least recently used.
        expect(await store.readPosition('a'), const Duration(seconds: 10));

        await store.writePosition('c', const Duration(seconds: 30));
        expect(await store.readPosition('b'), isNull);
        expect(await store.readPosition('a'), const Duration(seconds: 10));
        expect(await store.readPosition('c'), const Duration(seconds: 30));

        await store.clear();
        expect(await store.readPosition('a'), isNull);
      },
    );
  });

  group('FilePlaybackHistoryStore', () {
    test(
      'persists positions across instances and tolerates corrupt JSON',
      () async {
        final dir = await Directory.systemTemp.createTemp('brighton_history_');
        addTearDown(() => dir.delete(recursive: true));
        final file = File('${dir.path}/history.json');

        final first = FilePlaybackHistoryStore(file: file, maxEntries: 5);
        await first.writePosition('ep1', const Duration(seconds: 42));
        await first.writePosition('ep2', const Duration(seconds: 95));

        final second = FilePlaybackHistoryStore(file: file, maxEntries: 5);
        expect(await second.readPosition('ep1'), const Duration(seconds: 42));
        expect(await second.readPosition('ep2'), const Duration(seconds: 95));

        await second.removePosition('ep1');
        final third = FilePlaybackHistoryStore(file: file, maxEntries: 5);
        expect(await third.readPosition('ep1'), isNull);

        await file.writeAsString('{broken-json');
        final resilient = FilePlaybackHistoryStore(file: file, maxEntries: 5);
        expect(await resilient.readPosition('ep2'), isNull);
      },
    );
  });

  group('BrightonPlaybackHistoryBinder', () {
    test('restores saved position on attach and saves on detach', () async {
      final store = MemoryPlaybackHistoryStore();
      await store.writePosition('movie-1', const Duration(seconds: 35));

      final controller = _FakeHistoryController(
        duration: const Duration(minutes: 2),
      );
      final binder = BrightonPlaybackHistoryBinder(store: store);

      await binder.attach(controller, mediaKey: 'movie-1');
      expect(controller.seekHistory, [const Duration(seconds: 35)]);

      controller.fakePosition = const Duration(seconds: 68);
      await binder.detach();
      expect(await store.readPosition('movie-1'), const Duration(seconds: 68));

      controller.dispose();
    });

    test('clears saved entry when playback completes', () async {
      final store = MemoryPlaybackHistoryStore();
      await store.writePosition('movie-2', const Duration(seconds: 40));

      final controller = _FakeHistoryController(
        duration: const Duration(seconds: 60),
      );
      final binder = BrightonPlaybackHistoryBinder(store: store);
      await binder.attach(controller, mediaKey: 'movie-2');

      controller.fakeCompleted = true;
      controller.notifyListeners();
      await Future<void>.delayed(Duration.zero);

      expect(await store.readPosition('movie-2'), isNull);
      await binder.dispose();
      controller.dispose();
    });
  });
}

class _FakeHistoryController extends BrightonVideoController {
  _FakeHistoryController({required Duration duration})
    : _fakeDuration = duration,
      super(sourceUrl: 'asset:///assets/history_demo.mp4');

  final Duration _fakeDuration;
  Duration fakePosition = Duration.zero;
  bool fakeCompleted = false;
  final List<Duration> seekHistory = [];

  @override
  bool get isInitialized => true;

  @override
  Duration get duration => _fakeDuration;

  @override
  Duration get position => fakePosition;

  @override
  bool get isCompleted => fakeCompleted;

  @override
  Future<void> seekTo(Duration target) async {
    fakePosition = target;
    seekHistory.add(target);
  }
}
