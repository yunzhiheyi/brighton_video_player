import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Serializes SystemChrome orientation and immersive UI mode transitions so
/// rapid fullscreen/rotation updates never race out of order.
class SystemUiCoordinator {
  bool _didOverride = false;
  List<DeviceOrientation>? _orientationRestore;
  int _revision = 0;
  Future<void> _task = Future<void>.value();

  bool get didOverride => _didOverride;

  void update({
    required bool fullscreen,
    bool rotate = false,
    required List<DeviceOrientation> fullscreenOrientations,
    required List<DeviceOrientation>? restoreOrientations,
    SystemUiMode restoreSystemUiMode = SystemUiMode.edgeToEdge,
  }) {
    final revision = ++_revision;
    final restore = fullscreen || rotate
        ? restoreOrientations
        : _orientationRestore ?? restoreOrientations;
    final orientations = restore == null
        ? null
        : List<DeviceOrientation>.of(restore);
    final targetFullscreen = List<DeviceOrientation>.of(fullscreenOrientations);
    _didOverride = fullscreen || rotate;
    _orientationRestore = _didOverride ? orientations : null;

    _task = _task
        .then((_) async {
          if (revision != _revision) return;
          await SystemChrome.setEnabledSystemUIMode(
            fullscreen ? SystemUiMode.immersiveSticky : restoreSystemUiMode,
          );
          if (revision != _revision || orientations == null) return;
          await SystemChrome.setPreferredOrientations(
            fullscreen
                ? targetFullscreen
                : rotate
                ? const [
                    DeviceOrientation.landscapeLeft,
                    DeviceOrientation.landscapeRight,
                  ]
                : orientations,
          );
        })
        .catchError((Object error, StackTrace stack) {
          debugPrint('Could not update player system UI: $error');
        });
  }
}
