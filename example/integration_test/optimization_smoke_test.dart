import 'dart:io';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/src/playback_hint_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('optimization hint persistence and media identity on device', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp(
        'brighton-device-hints-',
      );
      try {
        final file = File('${root.path}/hints.json');
        final key = ResourceKey(
          tenant: 'device',
          permissionScope: 'user',
          contentId: 'video',
          assetVersion: 'v1',
        );
        final source = MediaSource(
          key: key,
          uri: Uri.parse('https://cdn.example/v'),
          headers: {'Authorization': 'private'},
          allowInsecureHeaders: false,
        );
        final store = PlaybackHintStore(file, segmentBytes: 2000000);
        await store.save([source.requestFingerprint]);
        expect(await PlaybackHintStore(file, segmentBytes: 2000000).load(), [
          source.requestFingerprint,
        ]);
        expect(await file.readAsString(), isNot(contains('private')));
        expect(await file.readAsString(), isNot(contains('cdn.example')));
        await Future.wait([
          store.save([key.digest]),
          store.save([]),
        ]);
        expect(await store.load(), isEmpty);
        expect(
          () => MediaSource(
            key: key,
            uri: Uri.parse('http://cdn.example/v'),
            headers: {'Authorization': 'private'},
            allowInsecureHeaders: false,
          ),
          throwsArgumentError,
        );
      } finally {
        await root.delete(recursive: true);
      }
    });
  });
}
