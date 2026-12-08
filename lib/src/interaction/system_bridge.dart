/// Optional host-supplied bridge for OS-level playback integrations such as
/// native screen brightness, system volume, Picture-in-Picture (PiP),
/// wake-lock, and audio focus.
///
/// Keeping this as a pure interface avoids forcing third-party platform
/// plugins onto consumers who only need core video playback.
abstract class BrightonSystemBridge {
  const BrightonSystemBridge();

  /// Reads the current system screen brightness in `[0.0, 1.0]`, if supported.
  Future<double?> getScreenBrightness() async => null;

  /// Applies screen brightness in `[0.0, 1.0]`.
  Future<void> setScreenBrightness(double brightness) async {}

  /// Restores the OS-managed automatic screen brightness when the player closes.
  Future<void> resetScreenBrightness() async {}

  /// Reads the current OS media volume in `[0.0, 1.0]`, if supported.
  Future<double?> getSystemVolume() async => null;

  /// Applies OS media volume in `[0.0, 1.0]`.
  Future<void> setSystemVolume(double volume) async {}

  /// Returns true if the current platform/device supports Picture-in-Picture.
  Future<bool> isPictureInPictureSupported() async => false;

  /// Attempts to enter Picture-in-Picture mode, returning true if entered.
  Future<bool> enterPictureInPicture() async => false;

  /// Optional stream emitting `true` when entering Picture-in-Picture and
  /// `false` when leaving, allowing the player to hide chrome in PiP mode.
  Stream<bool>? get onPictureInPictureModeChanged => null;

  /// Keeps the screen awake while video is actively playing.
  Future<void> setKeepScreenOn(bool enabled) async {}

  /// Requests OS audio focus before playback starts.
  Future<bool> requestAudioFocus() async => true;

  /// Releases OS audio focus when playback pauses or finishes.
  Future<void> abandonAudioFocus() async {}
}

/// Default no-op implementation of [BrightonSystemBridge].
class NoopBrightonSystemBridge extends BrightonSystemBridge {
  const NoopBrightonSystemBridge();
}

/// Closure-backed [BrightonSystemBridge] so host apps can wire platform
/// plugins (e.g. `screen_brightness`, `volume_controller`, `wakelock_plus`,
/// `audio_session`) inline without subclassing.
class CallbackBrightonSystemBridge extends BrightonSystemBridge {
  const CallbackBrightonSystemBridge({
    this.onGetScreenBrightness,
    this.onSetScreenBrightness,
    this.onResetScreenBrightness,
    this.onGetSystemVolume,
    this.onSetSystemVolume,
    this.onIsPictureInPictureSupported,
    this.onEnterPictureInPicture,
    this.pipModeStream,
    this.onSetKeepScreenOn,
    this.onRequestAudioFocus,
    this.onAbandonAudioFocus,
  });

  final Future<double?> Function()? onGetScreenBrightness;
  final Future<void> Function(double brightness)? onSetScreenBrightness;
  final Future<void> Function()? onResetScreenBrightness;
  final Future<double?> Function()? onGetSystemVolume;
  final Future<void> Function(double volume)? onSetSystemVolume;
  final Future<bool> Function()? onIsPictureInPictureSupported;
  final Future<bool> Function()? onEnterPictureInPicture;
  final Stream<bool>? pipModeStream;
  final Future<void> Function(bool enabled)? onSetKeepScreenOn;
  final Future<bool> Function()? onRequestAudioFocus;
  final Future<void> Function()? onAbandonAudioFocus;

  @override
  Future<double?> getScreenBrightness() =>
      onGetScreenBrightness?.call() ?? super.getScreenBrightness();

  @override
  Future<void> setScreenBrightness(double brightness) =>
      onSetScreenBrightness?.call(brightness) ??
      super.setScreenBrightness(brightness);

  @override
  Future<void> resetScreenBrightness() =>
      onResetScreenBrightness?.call() ?? super.resetScreenBrightness();

  @override
  Future<double?> getSystemVolume() =>
      onGetSystemVolume?.call() ?? super.getSystemVolume();

  @override
  Future<void> setSystemVolume(double volume) =>
      onSetSystemVolume?.call(volume) ?? super.setSystemVolume(volume);

  @override
  Future<bool> isPictureInPictureSupported() =>
      onIsPictureInPictureSupported?.call() ??
      super.isPictureInPictureSupported();

  @override
  Future<bool> enterPictureInPicture() =>
      onEnterPictureInPicture?.call() ?? super.enterPictureInPicture();

  @override
  Stream<bool>? get onPictureInPictureModeChanged => pipModeStream;

  @override
  Future<void> setKeepScreenOn(bool enabled) =>
      onSetKeepScreenOn?.call(enabled) ?? super.setKeepScreenOn(enabled);

  @override
  Future<bool> requestAudioFocus() =>
      onRequestAudioFocus?.call() ?? super.requestAudioFocus();

  @override
  Future<void> abandonAudioFocus() =>
      onAbandonAudioFocus?.call() ?? super.abandonAudioFocus();
}
