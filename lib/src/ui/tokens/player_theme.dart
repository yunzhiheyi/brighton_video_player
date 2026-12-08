import 'package:flutter/material.dart';

/// Unified visual design tokens shared across built-in and custom player skins.
class BrightonPlayerTheme {
  const BrightonPlayerTheme({
    this.accentColor = const Color(0xFF7CC4FF),
    this.iconColor = Colors.white,
    this.blurSigma = 16.0,
    this.enableBlur = true,
    this.topButtonSize = 32.0,
    this.centerPlaySize = 48.0,
    this.compactCenterPlaySize = 42.0,
    this.centerSkipSize = 36.0,
    this.compactCenterSkipSize = 34.0,
    this.bottomButtonSize = 28.0,
    this.barHeight = 3.2,
    this.draggingBarHeight = 5.5,
    this.thumbRadius = 5.0,
    this.draggingThumbRadius = 7.5,
  });

  /// Preset tuned for Apple Liquid Glass frosted pills.
  static const liquidGlass = BrightonPlayerTheme(
    accentColor: Color(0xFF7CC4FF),
    blurSigma: 16.0,
  );

  /// Preset tuned for YouTube / Bilibili streaming pro chrome.
  static const streamingPro = BrightonPlayerTheme(
    accentColor: Color(0xFFFF4D4F),
    blurSigma: 14.0,
  );

  /// Preset tuned for low-end devices with Gaussian blur disabled.
  static const lowPower = BrightonPlayerTheme(
    accentColor: Color(0xFF7CC4FF),
    blurSigma: 0.0,
    enableBlur: false,
  );

  final Color accentColor;
  final Color iconColor;
  final double blurSigma;

  /// Set to `false` on low-end devices to replace `BackdropFilter` with a
  /// lightweight translucent fill and eliminate offscreen blur passes.
  final bool enableBlur;
  final double topButtonSize;
  final double centerPlaySize;
  final double compactCenterPlaySize;
  final double centerSkipSize;
  final double compactCenterSkipSize;
  final double bottomButtonSize;
  final double barHeight;
  final double draggingBarHeight;
  final double thumbRadius;
  final double draggingThumbRadius;

  double get effectiveBlurSigma => enableBlur ? blurSigma : 0.0;

  BrightonPlayerTheme copyWith({
    Color? accentColor,
    Color? iconColor,
    double? blurSigma,
    bool? enableBlur,
    double? topButtonSize,
    double? centerPlaySize,
    double? compactCenterPlaySize,
    double? centerSkipSize,
    double? compactCenterSkipSize,
    double? bottomButtonSize,
    double? barHeight,
    double? draggingBarHeight,
    double? thumbRadius,
    double? draggingThumbRadius,
  }) => BrightonPlayerTheme(
    accentColor: accentColor ?? this.accentColor,
    iconColor: iconColor ?? this.iconColor,
    blurSigma: blurSigma ?? this.blurSigma,
    enableBlur: enableBlur ?? this.enableBlur,
    topButtonSize: topButtonSize ?? this.topButtonSize,
    centerPlaySize: centerPlaySize ?? this.centerPlaySize,
    compactCenterPlaySize: compactCenterPlaySize ?? this.compactCenterPlaySize,
    centerSkipSize: centerSkipSize ?? this.centerSkipSize,
    compactCenterSkipSize: compactCenterSkipSize ?? this.compactCenterSkipSize,
    bottomButtonSize: bottomButtonSize ?? this.bottomButtonSize,
    barHeight: barHeight ?? this.barHeight,
    draggingBarHeight: draggingBarHeight ?? this.draggingBarHeight,
    thumbRadius: thumbRadius ?? this.thumbRadius,
    draggingThumbRadius: draggingThumbRadius ?? this.draggingThumbRadius,
  );
}
