import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BrightonPlaylistController', () {
    const items = [
      BrightonPlaylistItem(id: 'ep1', sourceUrl: 'asset:///assets/ep1.mp4'),
      BrightonPlaylistItem(id: 'ep2', sourceUrl: 'asset:///assets/ep2.mp4'),
      BrightonPlaylistItem(id: 'ep3', sourceUrl: 'asset:///assets/ep3.mp4'),
    ];

    test(
      'navigates next/previous, restarts past threshold, and closes old slots',
      () async {
        final created = <String, _StubPlaylistController>{};
        final playlist = BrightonPlaylistController(
          restartThreshold: const Duration(seconds: 3),
          controllerBuilder: (item, autoPlay) {
            final c = _StubPlaylistController(
              item.sourceUrl,
              autoPlay: autoPlay,
            );
            created[item.id] = c;
            return c;
          },
        );

        await playlist.setItems(items, initialIndex: 0, autoPlay: true);
        expect(playlist.currentIndex, 0);
        expect(playlist.currentItem?.id, 'ep1');
        expect(playlist.hasPrevious, isFalse);
        expect(playlist.hasNext, isTrue);

        expect(await playlist.next(), isTrue);
        expect(playlist.currentIndex, 1);
        expect(created['ep1']?.closed, isTrue);

        // Past restartThreshold: previous() restarts current item instead of jumping back.
        created['ep2']!.fakePosition = const Duration(seconds: 10);
        expect(await playlist.previous(), isTrue);
        expect(playlist.currentIndex, 1);
        expect(created['ep2']!.seekTargets, [Duration.zero]);

        // Within restartThreshold: previous() jumps back to ep1.
        created['ep2']!.fakePosition = const Duration(seconds: 1);
        expect(await playlist.previous(), isTrue);
        expect(playlist.currentIndex, 0);
        expect(created['ep2']?.closed, isTrue);

        await playlist.close();
      },
    );

    test(
      'supports repeatAll wrap-around and repeatOne completion replay',
      () async {
        final created = <String, _StubPlaylistController>{};
        final playlist = BrightonPlaylistController(
          repeatMode: BrightonPlaylistRepeatMode.repeatAll,
          controllerBuilder: (item, autoPlay) {
            final c = _StubPlaylistController(
              item.sourceUrl,
              autoPlay: autoPlay,
            );
            created[item.id] = c;
            return c;
          },
        );

        await playlist.setItems(items, initialIndex: 2, autoPlay: true);
        expect(playlist.hasNext, isTrue);
        expect(await playlist.next(), isTrue);
        expect(playlist.currentIndex, 0);

        playlist.setRepeatMode(BrightonPlaylistRepeatMode.repeatOne);
        final active = created['ep1']!;
        active.fakeCompleted = true;
        active.notifyListeners();
        await Future<void>.delayed(Duration.zero);

        expect(playlist.currentIndex, 0);
        expect(active.seekTargets, [Duration.zero]);

        await playlist.close();
      },
    );
  });
}

class _StubPlaylistController extends BrightonVideoController {
  _StubPlaylistController(String url, {super.autoPlay = false})
    : super(sourceUrl: url);

  bool closed = false;
  bool fakeCompleted = false;
  Duration fakePosition = Duration.zero;
  final List<Duration> seekTargets = [];

  @override
  bool get isInitialized => true;

  @override
  bool get isCompleted => fakeCompleted;

  @override
  Duration get position => fakePosition;

  @override
  Future<void> initialize() async {
    notifyListeners();
  }

  @override
  Future<void> play() async {
    fakeCompleted = false;
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration target) async {
    fakePosition = target;
    seekTargets.add(target);
  }

  @override
  Future<void> close() async {
    closed = true;
    dispose();
  }
}
