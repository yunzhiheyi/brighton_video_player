import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';

/// Observable snapshot of [DemoSystemBridge] so the example UI can display
/// live brightness, volume, wake-lock, audio-focus, and PiP transitions.
class DemoSystemBridgeState {
  const DemoSystemBridgeState({
    this.brightness = 0.85,
    this.systemVolume = 1.0,
    this.keepScreenOn = false,
    this.hasAudioFocus = false,
    this.pipAttempts = 0,
  });

  final double brightness;
  final double systemVolume;
  final bool keepScreenOn;
  final bool hasAudioFocus;
  final int pipAttempts;

  DemoSystemBridgeState copyWith({
    double? brightness,
    double? systemVolume,
    bool? keepScreenOn,
    bool? hasAudioFocus,
    int? pipAttempts,
  }) => DemoSystemBridgeState(
    brightness: brightness ?? this.brightness,
    systemVolume: systemVolume ?? this.systemVolume,
    keepScreenOn: keepScreenOn ?? this.keepScreenOn,
    hasAudioFocus: hasAudioFocus ?? this.hasAudioFocus,
    pipAttempts: pipAttempts ?? this.pipAttempts,
  );
}

/// Interactive reference implementation of [BrightonSystemBridge] used by the
/// demo app without requiring extra native plugins in the core package.
///
/// ### Production integration recipe (copy into your host app)
/// Add the platform plugins you need in your app's `pubspec.yaml`
/// (`screen_brightness`, `volume_controller`, `wakelock_plus`, `audio_session`)
/// and construct a [CallbackBrightonSystemBridge]:
///
/// ```dart
/// final systemBridge = CallbackBrightonSystemBridge(
///   onGetScreenBrightness: () => ScreenBrightness.instance.application,
///   onSetScreenBrightness: (v) =>
///       ScreenBrightness.instance.setApplicationScreenBrightness(v),
///   onGetSystemVolume: () => VolumeController.instance.getVolume(),
///   onSetSystemVolume: (v) => VolumeController.instance.setVolume(v),
///   onSetKeepScreenOn: (on) =>
///       on ? WakelockPlus.enable() : WakelockPlus.disable(),
///   onRequestAudioFocus: () async {
///     final session = await AudioSession.instance;
///     await session.configure(const AudioSessionConfiguration.music());
///     return session.setActive(true);
///   },
///   onAbandonAudioFocus: () async {
///     final session = await AudioSession.instance;
///     await session.setActive(false);
///   },
/// );
/// ```
class DemoSystemBridge extends BrightonSystemBridge {
  DemoSystemBridge({this._onPipRequested});

  final VoidCallback? _onPipRequested;
  final ValueNotifier<DemoSystemBridgeState> state = ValueNotifier(
    const DemoSystemBridgeState(),
  );

  @override
  Future<double?> getScreenBrightness() async => state.value.brightness;

  @override
  Future<void> setScreenBrightness(double brightness) async {
    state.value = state.value.copyWith(
      brightness: brightness.clamp(0.0, 1.0).toDouble(),
    );
  }

  @override
  Future<double?> getSystemVolume() async => state.value.systemVolume;

  @override
  Future<void> setSystemVolume(double volume) async {
    state.value = state.value.copyWith(
      systemVolume: volume.clamp(0.0, 1.0).toDouble(),
    );
  }

  @override
  Future<bool> isPictureInPictureSupported() async => true;

  @override
  Future<bool> enterPictureInPicture() async {
    state.value = state.value.copyWith(
      pipAttempts: state.value.pipAttempts + 1,
    );
    _onPipRequested?.call();
    return true;
  }

  @override
  Future<void> setKeepScreenOn(bool enabled) async {
    if (state.value.keepScreenOn == enabled) return;
    state.value = state.value.copyWith(keepScreenOn: enabled);
  }

  @override
  Future<bool> requestAudioFocus() async {
    if (!state.value.hasAudioFocus) {
      state.value = state.value.copyWith(hasAudioFocus: true);
    }
    return true;
  }

  @override
  Future<void> abandonAudioFocus() async {
    if (state.value.hasAudioFocus) {
      state.value = state.value.copyWith(hasAudioFocus: false);
    }
  }

  void dispose() => state.dispose();
}
