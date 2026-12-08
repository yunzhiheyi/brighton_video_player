import 'package:flutter/widgets.dart';

import 'playback_error_classifier.dart';

/// Unified localization bundle for player error messages and selector sheets.
@immutable
class BrightonPlayerStrings {
  const BrightonPlayerStrings({
    required this.qualityTitle,
    required this.qualityAdaptive,
    required this.subtitlesTitle,
    required this.subtitlesOff,
    this.audioTracksTitle = 'Audio',
    this.audioTrackDefault = 'Default',
    required this.errorNetwork,
    required this.errorPermission,
    required this.errorTimeout,
    required this.errorNotFound,
    required this.errorServer,
    required this.errorUnsupportedFormat,
    required this.errorSourceUnavailable,
    required this.errorUnknown,
  });

  final String qualityTitle;
  final String qualityAdaptive;
  final String subtitlesTitle;
  final String subtitlesOff;
  final String audioTracksTitle;
  final String audioTrackDefault;
  final String errorNetwork;
  final String errorPermission;
  final String errorTimeout;
  final String errorNotFound;
  final String errorServer;
  final String errorUnsupportedFormat;
  final String errorSourceUnavailable;
  final String errorUnknown;

  static const BrightonPlayerStrings en = BrightonPlayerStrings(
    qualityTitle: 'Quality',
    qualityAdaptive: 'Adaptive',
    subtitlesTitle: 'Subtitles',
    subtitlesOff: 'Off',
    audioTracksTitle: 'Audio',
    audioTrackDefault: 'Default',
    errorNetwork: 'Network connection failed. Unable to load video.',
    errorPermission: 'Access denied. Unable to play this video.',
    errorTimeout: 'Video loading timed out. Check your connection and retry.',
    errorNotFound: 'Video resource not found or expired.',
    errorServer: 'Server error. Unable to load video right now.',
    errorUnsupportedFormat: 'Unsupported video format.',
    errorSourceUnavailable: 'Video source is temporarily unavailable.',
    errorUnknown: 'Failed to load video. Please try again.',
  );

  static const BrightonPlayerStrings zh = BrightonPlayerStrings(
    qualityTitle: '清晰度',
    qualityAdaptive: '自动适配',
    subtitlesTitle: '字幕',
    subtitlesOff: '关闭',
    audioTracksTitle: '音轨',
    audioTrackDefault: '默认',
    errorNetwork: '网络连接失败，无法正确加载视频',
    errorPermission: '资源加载无权限，无法访问视频',
    errorTimeout: '视频加载超时，请检查网络后重试',
    errorNotFound: '视频资源不存在或已失效',
    errorServer: '服务端异常，暂时无法加载视频',
    errorUnsupportedFormat: '视频格式不受支持，无法播放',
    errorSourceUnavailable: '视频源暂不可用，请稍后重试',
    errorUnknown: '视频加载失败，请稍后重试',
  );

  /// Resolves [BrightonPlayerStrings] for [locale], defaulting to [en].
  static BrightonPlayerStrings forLocale(Locale? locale) {
    if (locale != null && locale.languageCode.toLowerCase() == 'zh') {
      return zh;
    }
    return en;
  }

  /// Resolves [BrightonPlayerStrings] from the ambient [Localizations] locale.
  static BrightonPlayerStrings of(BuildContext context) =>
      forLocale(Localizations.maybeLocaleOf(context));

  /// Returns the localized error message for [type].
  String errorMessage(BrightonVideoErrorType type) {
    switch (type) {
      case BrightonVideoErrorType.network:
        return errorNetwork;
      case BrightonVideoErrorType.permission:
        return errorPermission;
      case BrightonVideoErrorType.timeout:
        return errorTimeout;
      case BrightonVideoErrorType.notFound:
        return errorNotFound;
      case BrightonVideoErrorType.server:
        return errorServer;
      case BrightonVideoErrorType.unsupportedFormat:
        return errorUnsupportedFormat;
      case BrightonVideoErrorType.sourceUnavailable:
        return errorSourceUnavailable;
      case BrightonVideoErrorType.unknown:
        return errorUnknown;
    }
  }
}
