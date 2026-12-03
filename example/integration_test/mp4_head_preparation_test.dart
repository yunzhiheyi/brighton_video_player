import 'dart:async';
import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final action in ['precache', 'background download', 'remove cache']) {
    testWidgets('cancelled $action closes the pending MP4 connection', (
      _,
    ) async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final handshaking = Completer<void>();
      final disconnected = Completer<void>();
      Socket? peer;
      final incoming = server.listen((socket) {
        if (peer != null) {
          socket.destroy();
          return;
        }
        peer = socket;
        socket.listen(
          (data) {
            // Confirm the client has begun TLS before cancelling its HEAD.
            if (!handshaking.isCompleted &&
                data.isNotEmpty &&
                data.first == 22) {
              handshaking.complete();
            }
          },
          onDone: () {
            if (!disconnected.isCompleted) disconnected.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!disconnected.isCompleted) disconnected.complete();
          },
        );
      });
      final controller = BrightonVideoController(
        sourceUrl: 'https://127.0.0.1:${server.port}/video.mp4',
      );
      try {
        final pending = action == 'background download'
            ? controller.downloadInBackground()
            : controller.preCache(downloadNow: false);
        // Attach an error handler while waiting for the socket observation.
        pending.ignore();
        await handshaking.future.timeout(const Duration(seconds: 12));
        expect(disconnected.isCompleted, isFalse);
        if (action == 'remove cache') {
          await controller.removeCache();
        } else {
          await controller.cancelBackgroundDownload();
        }
        await pending.timeout(const Duration(seconds: 3));
        await disconnected.future.timeout(const Duration(seconds: 3));
        expect(await controller.isCached(checkFull: true), isFalse);
      } finally {
        await controller.cancelBackgroundDownload();
        await controller.close();
        peer?.destroy();
        await incoming.cancel();
        await server.close();
      }
    }, skip: !Platform.isIOS && !Platform.isAndroid);
  }
}
