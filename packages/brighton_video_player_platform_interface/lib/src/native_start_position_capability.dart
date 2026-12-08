import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// Internal HTTP header consumed by native Brighton players that support
/// initial start-position preparation without an extra post-init seek.
const String brightonStartPositionHeader = 'X-Brighton-Start-Position-Ms';

/// Capability marker implemented by [VideoPlayerPlatform] backends that strip
/// [brightonStartPositionHeader] from outbound network requests and apply it
/// natively during media preparation.
abstract interface class BrightonStartPositionCapablePlatform {
  bool get supportsStartPositionHeader;
}

/// Returns true only when the active [VideoPlayerPlatform.instance] explicitly
/// advertises native start-position header support.
bool activeVideoPlayerSupportsStartPositionHeader() {
  final platform = VideoPlayerPlatform.instance;
  return platform is BrightonStartPositionCapablePlatform &&
      (platform as BrightonStartPositionCapablePlatform)
          .supportsStartPositionHeader;
}
