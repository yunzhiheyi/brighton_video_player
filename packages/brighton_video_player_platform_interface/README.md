# brighton_video_player_platform_interface

A common platform interface and shared engine contracts for the
`brighton_video_player` federated plugin ecosystem.

Platform-specific implementations (`brighton_native_android`,
`brighton_native_avfoundation`) depend solely on this package rather than the
app-facing `brighton_video_player` package, avoiding circular dependencies and
enabling independent publishing to pub.dev.
