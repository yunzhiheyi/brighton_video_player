// Standalone diagnostic main: run normally, without the integration-test binding.
// System screenshots must be taken externally; native position is not visual proof.
import 'dart:async';
import 'dart:convert';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_android/video_player_android.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  AndroidVideoPlayer.registerWith();
  runApp(const MaterialApp(home: _Probe()));
}

class _Probe extends StatefulWidget {
  const _Probe();
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  final _modes = const String.fromEnvironment(
    'SURFACE_MODES',
    defaultValue:
        'brighton_platform,official_bare,official_fitted,brighton_texture,official_bare,brighton_platform',
  ).split(',');
  static const _url = String.fromEnvironment(
    'SURFACE_URL',
    defaultValue: 'http://127.0.0.1:18849/01.mp4',
  );
  VideoPlayerController? _player;
  BrightonVideoController? _brighton;
  var _index = -1;
  var _mode = '';

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  Future<void> _record(String stage) async {
    final player = _player!;
    final record = {
      'index': _index,
      'epochMs': DateTime.now().millisecondsSinceEpoch,
      'mode': _mode,
      'stage': stage,
      'viewType': player.viewType.name,
      'positionMs': (await player.position)?.inMilliseconds,
      'playing': player.value.isPlaying,
      'buffering': player.value.isBuffering,
      'error': player.value.errorDescription,
    };
    debugPrintSynchronously('BRIGHTON_SURFACE=${jsonEncode(record)}');
  }

  Future<void> _release() async {
    final player = _player;
    final brighton = _brighton;
    _player = null;
    _brighton = null;
    setState(() {});
    await WidgetsBinding.instance.endOfFrame;
    if (brighton != null) {
      await brighton.close();
    } else {
      await player?.dispose();
    }
  }

  Future<void> _run() async {
    try {
      for (var i = 0; i < _modes.length; i++) {
        _index = i;
        _mode = _modes[i];
        if (_mode.startsWith('brighton_')) {
          _brighton = BrightonVideoController(
            sourceUrl: _url,
            autoPlay: false,
            loop: true,
            enableBackgroundCaching: false,
            playbackStrategy: BrightonPlaybackStrategy.directOnly,
            viewType: switch (_mode) {
              'brighton_platform' => VideoViewType.platformView,
              'brighton_texture' => VideoViewType.textureView,
              _ => null,
            },
          );
          await _brighton!.initialize();
          _player = _brighton!.videoPlayerControllerOrNull!;
        } else {
          _player = VideoPlayerController.networkUrl(
            Uri.parse(_url),
            viewType: VideoViewType.platformView,
          );
          await _player!.initialize();
          await _player!.setLooping(true);
        }
        setState(() {});
        await WidgetsBinding.instance.endOfFrame;
        if (_brighton != null) {
          await _brighton!.play();
        } else {
          await _player!.play();
        }
        await _record('playing');
        for (var j = 0; j < 4; j++) {
          await Future<void>.delayed(const Duration(seconds: 2));
          await _record('progress');
        }
        if (_brighton != null) {
          await _brighton!.pause();
        } else {
          await _player!.pause();
        }
        await _record('paused');
        await Future<void>.delayed(const Duration(seconds: 2));
        await _release();
      }
      debugPrintSynchronously('BRIGHTON_SURFACE_DONE');
    } catch (error, stack) {
      debugPrintSynchronously('BRIGHTON_SURFACE_ERROR=$error\n$stack');
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    Widget video = const ColoredBox(color: Colors.black);
    if (player != null) {
      if (_brighton != null) {
        video = BrightonVideoPlayer(
          controller: _brighton!,
          fullscreenOrientations: const [DeviceOrientation.portraitUp],
          restoreOrientations: const [DeviceOrientation.portraitUp],
        );
      } else if (_mode == 'official_fitted') {
        video = RepaintBoundary(
          child: ClipRect(
            child: FittedBox(
              child: SizedBox(
                width: player.value.size.width,
                height: player.value.size.height,
                child: VideoPlayer(player),
              ),
            ),
          ),
        );
      } else {
        video = Center(
          child: AspectRatio(
            aspectRatio: player.value.aspectRatio,
            child: VideoPlayer(player),
          ),
        );
      }
    }
    return Scaffold(
      backgroundColor: const Color(0xff121212),
      appBar: AppBar(title: Text('$_index / $_mode')),
      body: Center(child: SizedBox(width: 320, height: 560, child: video)),
    );
  }
}
