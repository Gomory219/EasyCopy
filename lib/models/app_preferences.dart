import 'package:flutter/material.dart';
import 'package:reader/config/app_config.dart';
import 'package:reader/models/network_preferences.dart';
import 'package:reader/models/shortcut_preferences.dart';
import 'package:reader/theme/app_theme.dart';

export 'package:reader/models/network_preferences.dart';

/// 繁简转换模式
enum ChineseConversionMode {
  /// 禁用转换
  disabled,

  /// 繁体 → 简体
  t2s,
}

enum AppThemePreference {
  system,
  pureWhite,
  pureBlack,
  warmLight,
  warmDark,
  lightOrange,
  softGreen,
  bluePink,
  lightBlueGreen,
}

String appThemePreferenceLabel(AppThemePreference value) {
  switch (value) {
    case AppThemePreference.system:
      return '跟随系统';
    case AppThemePreference.pureWhite:
      return '纯白';
    case AppThemePreference.pureBlack:
      return '纯黑';
    case AppThemePreference.warmLight:
      return '浅棕色';
    case AppThemePreference.warmDark:
      return '深棕色';
    case AppThemePreference.lightOrange:
      return '浅橙';
    case AppThemePreference.softGreen:
      return '豆沙绿';
    case AppThemePreference.bluePink:
      return '蓝粉渐变';
    case AppThemePreference.lightBlueGreen:
      return '浅蓝浅绿';
  }
}

enum ReaderScreenOrientation { portrait, landscape }

enum ReaderReadingDirection { topToBottom, leftToRight, rightToLeft }

enum ReaderPageFit { fitWidth, fitScreen }

enum ReaderOpeningPosition { top, center }

enum DownloadStorageMode { defaultDirectory, customDirectory }

T _enumValue<T extends Enum>(Iterable<T> values, Object? rawValue, T fallback) {
  final String value = (rawValue as String?)?.trim() ?? '';
  for (final T entry in values) {
    if (entry.name == value) {
      return entry;
    }
  }
  return fallback;
}

int _primaryTabIndex(Object? rawValue) {
  final int? parsed = rawValue is num
      ? rawValue.round()
      : int.tryParse((rawValue as String?)?.trim() ?? '');
  return (parsed ?? 0).clamp(0, 3);
}

double _clampRange(
  Object? rawValue,
  double minValue,
  double maxValue,
  double fallback,
) {
  final double? parsed = switch (rawValue) {
    num value => value.toDouble(),
    String value => double.tryParse(value.trim()),
    _ => null,
  };
  return parsed == null ? fallback : parsed.clamp(minValue, maxValue);
}

@immutable
class WallpaperPreferences {
  const WallpaperPreferences({
    this.enabled = false,
    this.imageFileName = '',
    this.brightness = defaultBrightness,
    this.blurSigma = defaultBlurSigma,
    this.cropLeft = 0.0,
    this.cropTop = 0.0,
    this.cropWidth = 1.0,
    this.cropHeight = 1.0,
  });

  static const double defaultBrightness = 0.55;
  static const double defaultBlurSigma = 12.0;
  static const double maxBlurSigma = 40.0;

  /// 最小裁剪边长。
  static const double minCropExtent = 0.05;

  factory WallpaperPreferences.fromJson(Map<String, Object?> json) {
    final double width = _clampRange(
      json['cropWidth'],
      minCropExtent,
      1.0,
      1.0,
    );
    final double height = _clampRange(
      json['cropHeight'],
      minCropExtent,
      1.0,
      1.0,
    );
    return WallpaperPreferences(
      enabled: (json['enabled'] as bool?) ?? false,
      imageFileName: ((json['imageFileName'] as String?) ?? '').trim(),
      brightness: _clampRange(json['brightness'], 0.0, 1.0, defaultBrightness),
      blurSigma: _clampRange(
        json['blurSigma'],
        0.0,
        maxBlurSigma,
        defaultBlurSigma,
      ),
      cropLeft: _clampRange(json['cropLeft'], 0.0, 1.0 - width, 0.0),
      cropTop: _clampRange(json['cropTop'], 0.0, 1.0 - height, 0.0),
      cropWidth: width,
      cropHeight: height,
    );
  }

  final bool enabled;
  final String imageFileName;
  final double brightness;
  final double blurSigma;

  /// 裁剪选区，取值 0~1。
  final double cropLeft;
  final double cropTop;
  final double cropWidth;
  final double cropHeight;

  bool get hasImage => imageFileName.trim().isNotEmpty;

  bool get isActive => enabled && hasImage;

  WallpaperPreferences copyWith({
    bool? enabled,
    String? imageFileName,
    double? brightness,
    double? blurSigma,
    double? cropLeft,
    double? cropTop,
    double? cropWidth,
    double? cropHeight,
  }) {
    return WallpaperPreferences(
      enabled: enabled ?? this.enabled,
      imageFileName: imageFileName ?? this.imageFileName,
      brightness: brightness ?? this.brightness,
      blurSigma: blurSigma ?? this.blurSigma,
      cropLeft: cropLeft ?? this.cropLeft,
      cropTop: cropTop ?? this.cropTop,
      cropWidth: cropWidth ?? this.cropWidth,
      cropHeight: cropHeight ?? this.cropHeight,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'enabled': enabled,
      'imageFileName': imageFileName,
      'brightness': brightness,
      'blurSigma': blurSigma,
      'cropLeft': cropLeft,
      'cropTop': cropTop,
      'cropWidth': cropWidth,
      'cropHeight': cropHeight,
    };
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is WallpaperPreferences &&
        other.enabled == enabled &&
        other.imageFileName == imageFileName &&
        other.brightness == brightness &&
        other.blurSigma == blurSigma &&
        other.cropLeft == cropLeft &&
        other.cropTop == cropTop &&
        other.cropWidth == cropWidth &&
        other.cropHeight == cropHeight;
  }

  @override
  int get hashCode => Object.hash(
    enabled,
    imageFileName,
    brightness,
    blurSigma,
    cropLeft,
    cropTop,
    cropWidth,
    cropHeight,
  );
}

@immutable
class DownloadPreferences {
  const DownloadPreferences({
    this.mode = DownloadStorageMode.defaultDirectory,
    this.customBasePath = '',
    this.customTreeUri = '',
    this.customDisplayPath = '',
    this.usePickedDirectoryAsRoot = false,
  });

  factory DownloadPreferences.fromJson(Map<String, Object?> json) {
    return DownloadPreferences(
      mode: _enumValue<DownloadStorageMode>(
        DownloadStorageMode.values,
        json['mode'],
        DownloadStorageMode.defaultDirectory,
      ),
      customBasePath: (json['customBasePath'] as String?)?.trim() ?? '',
      customTreeUri: (json['customTreeUri'] as String?)?.trim() ?? '',
      customDisplayPath: (json['customDisplayPath'] as String?)?.trim() ?? '',
      usePickedDirectoryAsRoot:
          (json['usePickedDirectoryAsRoot'] as bool?) ?? false,
    );
  }

  final DownloadStorageMode mode;
  final String customBasePath;
  final String customTreeUri;
  final String customDisplayPath;
  final bool usePickedDirectoryAsRoot;

  bool get usesDocumentTree =>
      mode == DownloadStorageMode.customDirectory &&
      customTreeUri.trim().isNotEmpty;

  bool get usesCustomDirectory =>
      mode == DownloadStorageMode.customDirectory &&
      (customTreeUri.trim().isNotEmpty || customBasePath.trim().isNotEmpty);

  String get displayPath {
    final String preferredDisplayPath = customDisplayPath.trim();
    if (preferredDisplayPath.isNotEmpty) {
      return preferredDisplayPath;
    }
    if (usesDocumentTree) {
      return customTreeUri.trim();
    }
    return customBasePath.trim();
  }

  bool hasSameStorageLocation(DownloadPreferences other) {
    return mode == other.mode &&
        customBasePath.trim() == other.customBasePath.trim() &&
        customTreeUri.trim() == other.customTreeUri.trim() &&
        usePickedDirectoryAsRoot == other.usePickedDirectoryAsRoot;
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'mode': mode.name,
      'customBasePath': customBasePath,
      'customTreeUri': customTreeUri,
      'customDisplayPath': customDisplayPath,
      'usePickedDirectoryAsRoot': usePickedDirectoryAsRoot,
    };
  }
}

@immutable
class ReaderPreferences {
  const ReaderPreferences({
    this.screenOrientation = ReaderScreenOrientation.portrait,
    this.readingDirection = ReaderReadingDirection.topToBottom,
    this.pageFit = ReaderPageFit.fitWidth,
    this.openingPosition = ReaderOpeningPosition.center,
    this.autoPageTurnSeconds = 0,
    this.keepScreenOn = false,
    this.showClock = false,
    this.showProgress = true,
    this.showBattery = true,
    this.showPageGap = true,
    this.useVolumeKeysForPaging = false,
    this.fullscreen = true,
    this.showChapterComments = true,
    this.disablePageTransitionAnimation = false,
    this.tapToTurnPage = false,
    this.doubleTapToZoom = true,
    this.bookMode = false,
  });

  factory ReaderPreferences.fromJson(Map<String, Object?> json) {
    return ReaderPreferences(
      screenOrientation: _enumValue<ReaderScreenOrientation>(
        ReaderScreenOrientation.values,
        json['screenOrientation'],
        ReaderScreenOrientation.portrait,
      ),
      readingDirection: _enumValue<ReaderReadingDirection>(
        ReaderReadingDirection.values,
        json['readingDirection'],
        ReaderReadingDirection.topToBottom,
      ),
      pageFit: _enumValue<ReaderPageFit>(
        ReaderPageFit.values,
        json['pageFit'],
        ReaderPageFit.fitWidth,
      ),
      openingPosition: _enumValue<ReaderOpeningPosition>(
        ReaderOpeningPosition.values,
        json['openingPosition'],
        ReaderOpeningPosition.center,
      ),
      autoPageTurnSeconds: ((json['autoPageTurnSeconds'] as num?) ?? 0)
          .round()
          .clamp(0, 10),
      keepScreenOn: (json['keepScreenOn'] as bool?) ?? false,
      showClock: (json['showClock'] as bool?) ?? false,
      showProgress: (json['showProgress'] as bool?) ?? true,
      showBattery: (json['showBattery'] as bool?) ?? true,
      showPageGap: (json['showPageGap'] as bool?) ?? true,
      useVolumeKeysForPaging:
          (json['useVolumeKeysForPaging'] as bool?) ?? false,
      fullscreen: (json['fullscreen'] as bool?) ?? true,
      showChapterComments: (json['showChapterComments'] as bool?) ?? true,
      disablePageTransitionAnimation:
          (json['disablePageTransitionAnimation'] as bool?) ?? false,
      tapToTurnPage: (json['tapToTurnPage'] as bool?) ?? false,
      doubleTapToZoom: (json['doubleTapToZoom'] as bool?) ?? true,
      bookMode: (json['bookMode'] as bool?) ?? false,
    );
  }

  final ReaderScreenOrientation screenOrientation;
  final ReaderReadingDirection readingDirection;
  final ReaderPageFit pageFit;
  final ReaderOpeningPosition openingPosition;
  final int autoPageTurnSeconds;
  final bool keepScreenOn;
  final bool showClock;
  final bool showProgress;
  final bool showBattery;
  final bool showPageGap;
  final bool useVolumeKeysForPaging;
  final bool fullscreen;
  final bool showChapterComments;
  final bool disablePageTransitionAnimation;
  final bool tapToTurnPage;
  final bool doubleTapToZoom;
  final bool bookMode;

  bool get isPaged =>
      readingDirection == ReaderReadingDirection.leftToRight ||
      readingDirection == ReaderReadingDirection.rightToLeft;

  ReaderPreferences copyWith({
    ReaderScreenOrientation? screenOrientation,
    ReaderReadingDirection? readingDirection,
    ReaderPageFit? pageFit,
    ReaderOpeningPosition? openingPosition,
    int? autoPageTurnSeconds,
    bool? keepScreenOn,
    bool? showClock,
    bool? showProgress,
    bool? showBattery,
    bool? showPageGap,
    bool? useVolumeKeysForPaging,
    bool? fullscreen,
    bool? showChapterComments,
    bool? disablePageTransitionAnimation,
    bool? tapToTurnPage,
    bool? doubleTapToZoom,
    bool? bookMode,
  }) {
    return ReaderPreferences(
      screenOrientation: screenOrientation ?? this.screenOrientation,
      readingDirection: readingDirection ?? this.readingDirection,
      pageFit: pageFit ?? this.pageFit,
      openingPosition: openingPosition ?? this.openingPosition,
      autoPageTurnSeconds: autoPageTurnSeconds ?? this.autoPageTurnSeconds,
      keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      showClock: showClock ?? this.showClock,
      showProgress: showProgress ?? this.showProgress,
      showBattery: showBattery ?? this.showBattery,
      showPageGap: showPageGap ?? this.showPageGap,
      useVolumeKeysForPaging:
          useVolumeKeysForPaging ?? this.useVolumeKeysForPaging,
      fullscreen: fullscreen ?? this.fullscreen,
      showChapterComments: showChapterComments ?? this.showChapterComments,
      disablePageTransitionAnimation:
          disablePageTransitionAnimation ?? this.disablePageTransitionAnimation,
      tapToTurnPage: tapToTurnPage ?? this.tapToTurnPage,
      doubleTapToZoom: doubleTapToZoom ?? this.doubleTapToZoom,
      bookMode: bookMode ?? this.bookMode,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'screenOrientation': screenOrientation.name,
      'readingDirection': readingDirection.name,
      'pageFit': pageFit.name,
      'openingPosition': openingPosition.name,
      'autoPageTurnSeconds': autoPageTurnSeconds,
      'keepScreenOn': keepScreenOn,
      'showClock': showClock,
      'showProgress': showProgress,
      'showBattery': showBattery,
      'showPageGap': showPageGap,
      'useVolumeKeysForPaging': useVolumeKeysForPaging,
      'fullscreen': fullscreen,
      'showChapterComments': showChapterComments,
      'disablePageTransitionAnimation': disablePageTransitionAnimation,
      'tapToTurnPage': tapToTurnPage,
      'doubleTapToZoom': doubleTapToZoom,
      'bookMode': bookMode,
    };
  }
}

enum AiTranslationPrefetchMode { disabled, byPage, byChapter }

enum AiTranslationThinkingMode { auto, disabled, low, high }

enum AiTranslationDockPosition { bottom, top }

@immutable
class AiTranslationPreferences {
  const AiTranslationPreferences({
    this.enabled = false,
    this.baseUrl = defaultBaseUrl,
    this.apiKey = '',
    this.model = defaultModel,
    this.targetLanguage = defaultTargetLanguage,
    this.customPrompt = '',
    this.thinkingMode = AiTranslationThinkingMode.auto,
    this.prefetchMode = AiTranslationPrefetchMode.byPage,
    this.prefetchPageCount = defaultPrefetchPageCount,
    this.prefetchChapterCount = defaultPrefetchChapterCount,
    this.prefetchConcurrency = defaultPrefetchConcurrency,
    this.overlayFontSize = defaultOverlayFontSize,
    this.overlayOpacity = defaultOverlayOpacity,
    this.overlayMaxHeightRatio = defaultOverlayMaxHeightRatio,
    this.dockPosition = AiTranslationDockPosition.bottom,
  });

  factory AiTranslationPreferences.fromJson(Map<String, Object?> json) {
    final String rawBaseUrl = (json['baseUrl'] as String?)?.trim() ?? '';
    final String rawModel = (json['model'] as String?)?.trim() ?? '';
    final String rawTargetLanguage =
        (json['targetLanguage'] as String?)?.trim() ?? '';
    final int parsedPageCount = _clampInt(
      json['prefetchPageCount'],
      1,
      10,
      defaultPrefetchPageCount,
    );
    final int parsedChapterCount = _clampInt(
      json['prefetchChapterCount'],
      0,
      2,
      defaultPrefetchChapterCount,
    );
    final int parsedConcurrency = _clampInt(
      json['prefetchConcurrency'],
      1,
      5,
      defaultPrefetchConcurrency,
    );
    return AiTranslationPreferences(
      enabled: (json['enabled'] as bool?) ?? false,
      baseUrl: rawBaseUrl.isEmpty ? defaultBaseUrl : rawBaseUrl,
      apiKey: (json['apiKey'] as String?)?.trim() ?? '',
      model: rawModel.isEmpty ? defaultModel : rawModel,
      targetLanguage: rawTargetLanguage.isEmpty
          ? defaultTargetLanguage
          : rawTargetLanguage,
      customPrompt: (json['customPrompt'] as String?)?.trim() ?? '',
      thinkingMode: _enumValue<AiTranslationThinkingMode>(
        AiTranslationThinkingMode.values,
        json['thinkingMode'],
        AiTranslationThinkingMode.auto,
      ),
      prefetchMode: _enumValue<AiTranslationPrefetchMode>(
        AiTranslationPrefetchMode.values,
        json['prefetchMode'],
        AiTranslationPrefetchMode.byPage,
      ),
      prefetchPageCount: parsedPageCount,
      prefetchChapterCount: parsedChapterCount,
      prefetchConcurrency: parsedConcurrency,
      overlayFontSize: _clampDouble(
        json['overlayFontSize'],
        minOverlayFontSize,
        maxOverlayFontSize,
        defaultOverlayFontSize,
      ),
      overlayOpacity: _clampDouble(
        json['overlayOpacity'],
        minOverlayOpacity,
        maxOverlayOpacity,
        defaultOverlayOpacity,
      ),
      overlayMaxHeightRatio: _clampDouble(
        json['overlayMaxHeightRatio'],
        minOverlayMaxHeightRatio,
        maxOverlayMaxHeightRatio,
        defaultOverlayMaxHeightRatio,
      ),
      dockPosition: _enumValue<AiTranslationDockPosition>(
        AiTranslationDockPosition.values,
        json['dockPosition'],
        AiTranslationDockPosition.bottom,
      ),
    );
  }

  static int _clampInt(
    Object? rawValue,
    int minValue,
    int maxValue,
    int fallback,
  ) {
    final int? parsed = rawValue is num
        ? rawValue.round()
        : int.tryParse((rawValue as String?)?.trim() ?? '');
    if (parsed == null) return fallback;
    return parsed.clamp(minValue, maxValue).toInt();
  }

  static double _clampDouble(
    Object? rawValue,
    double minValue,
    double maxValue,
    double fallback,
  ) {
    final double? parsed = rawValue is num
        ? rawValue.toDouble()
        : double.tryParse((rawValue as String?)?.trim() ?? '');
    if (parsed == null || !parsed.isFinite) return fallback;
    return parsed.clamp(minValue, maxValue).toDouble();
  }

  static const String defaultBaseUrl = 'https://api.openai.com/v1';
  static const String defaultModel = 'gpt-4o-mini';
  static const String defaultTargetLanguage = '简体中文';
  static const int defaultPrefetchPageCount = 1;
  static const int defaultPrefetchChapterCount = 0;
  static const int defaultPrefetchConcurrency = 2;
  static const double minOverlayFontSize = 11.5;
  static const double maxOverlayFontSize = 19.0;
  static const double defaultOverlayFontSize = 13.5;
  static const double minOverlayOpacity = 0.45;
  static const double maxOverlayOpacity = 0.98;
  static const double defaultOverlayOpacity = 0.86;
  static const double minOverlayMaxHeightRatio = 0.16;
  static const double maxOverlayMaxHeightRatio = 0.56;
  static const double defaultOverlayMaxHeightRatio = 0.28;

  final bool enabled;
  final String baseUrl;
  final String apiKey;
  final String model;
  final String targetLanguage;
  final String customPrompt;
  final AiTranslationThinkingMode thinkingMode;
  final AiTranslationPrefetchMode prefetchMode;
  final int prefetchPageCount;
  final int prefetchChapterCount;
  final int prefetchConcurrency;
  final double overlayFontSize;
  final double overlayOpacity;
  final double overlayMaxHeightRatio;
  final AiTranslationDockPosition dockPosition;

  bool get isConfigured =>
      baseUrl.trim().isNotEmpty &&
      apiKey.trim().isNotEmpty &&
      model.trim().isNotEmpty;

  AiTranslationPreferences copyWith({
    bool? enabled,
    String? baseUrl,
    String? apiKey,
    String? model,
    String? targetLanguage,
    String? customPrompt,
    AiTranslationThinkingMode? thinkingMode,
    AiTranslationPrefetchMode? prefetchMode,
    int? prefetchPageCount,
    int? prefetchChapterCount,
    int? prefetchConcurrency,
    double? overlayFontSize,
    double? overlayOpacity,
    double? overlayMaxHeightRatio,
    AiTranslationDockPosition? dockPosition,
  }) {
    return AiTranslationPreferences(
      enabled: enabled ?? this.enabled,
      baseUrl: baseUrl ?? this.baseUrl,
      apiKey: apiKey ?? this.apiKey,
      model: model ?? this.model,
      targetLanguage: targetLanguage ?? this.targetLanguage,
      customPrompt: customPrompt ?? this.customPrompt,
      thinkingMode: thinkingMode ?? this.thinkingMode,
      prefetchMode: prefetchMode ?? this.prefetchMode,
      prefetchPageCount: prefetchPageCount ?? this.prefetchPageCount,
      prefetchChapterCount: prefetchChapterCount ?? this.prefetchChapterCount,
      prefetchConcurrency: prefetchConcurrency ?? this.prefetchConcurrency,
      overlayFontSize: (overlayFontSize ?? this.overlayFontSize).clamp(
        minOverlayFontSize,
        maxOverlayFontSize,
      ),
      overlayOpacity: (overlayOpacity ?? this.overlayOpacity).clamp(
        minOverlayOpacity,
        maxOverlayOpacity,
      ),
      overlayMaxHeightRatio:
          (overlayMaxHeightRatio ?? this.overlayMaxHeightRatio).clamp(
            minOverlayMaxHeightRatio,
            maxOverlayMaxHeightRatio,
          ),
      dockPosition: dockPosition ?? this.dockPosition,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'enabled': enabled,
      'baseUrl': baseUrl.trim(),
      'apiKey': apiKey.trim(),
      'model': model.trim(),
      'targetLanguage': targetLanguage.trim(),
      'customPrompt': customPrompt.trim(),
      'thinkingMode': thinkingMode.name,
      'prefetchMode': prefetchMode.name,
      'prefetchPageCount': prefetchPageCount,
      'prefetchConcurrency': prefetchConcurrency,
      'prefetchChapterCount': prefetchChapterCount,
      'overlayFontSize': overlayFontSize,
      'overlayOpacity': overlayOpacity,
      'overlayMaxHeightRatio': overlayMaxHeightRatio,
      'dockPosition': dockPosition.name,
    };
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AiTranslationPreferences &&
        other.enabled == enabled &&
        other.baseUrl == baseUrl &&
        other.apiKey == apiKey &&
        other.model == model &&
        other.targetLanguage == targetLanguage &&
        other.customPrompt == customPrompt &&
        other.thinkingMode == thinkingMode &&
        other.prefetchMode == prefetchMode &&
        other.prefetchPageCount == prefetchPageCount &&
        other.prefetchChapterCount == prefetchChapterCount &&
        other.prefetchConcurrency == prefetchConcurrency &&
        other.overlayFontSize == overlayFontSize &&
        other.overlayOpacity == overlayOpacity &&
        other.overlayMaxHeightRatio == overlayMaxHeightRatio &&
        other.dockPosition == dockPosition;
  }

  @override
  int get hashCode => Object.hash(
    enabled,
    baseUrl,
    apiKey,
    model,
    targetLanguage,
    customPrompt,
    thinkingMode,
    prefetchMode,
    prefetchPageCount,
    prefetchChapterCount,
    prefetchConcurrency,
    overlayFontSize,
    overlayOpacity,
    overlayMaxHeightRatio,
    dockPosition,
  );
}

@immutable
class AppPreferences {
  const AppPreferences({
    this.themePreference = AppThemePreference.system,
    this.readerPreferences = const ReaderPreferences(),
    this.downloadPreferences = const DownloadPreferences(),
    this.wallpaperPreferences = const WallpaperPreferences(),
    this.shortcutPreferences = const ShortcutPreferences(),
    this.aiTranslationPreferences = const AiTranslationPreferences(),
    this.networkPreferences = const NetworkPreferences(),
    this.profileCollectionSort = AppConfig.defaultProfileCollectionSort,
    this.lastPrimaryTabIndex = 0,
    this.chineseConversionMode = ChineseConversionMode.disabled,
  });

  factory AppPreferences.fromJson(Map<String, Object?> json) {
    Map<String, Object?> section(String key) {
      final raw = json[key] as Map<Object?, Object?>?;
      if (raw is Map<String, Object?>) return raw;
      return raw?.map((key, value) => MapEntry(key.toString(), value)) ??
          const <String, Object?>{};
    }

    return AppPreferences(
      themePreference: _readThemePreference(json['themePreference']),
      readerPreferences: ReaderPreferences.fromJson(
        section('readerPreferences'),
      ),
      downloadPreferences: DownloadPreferences.fromJson(
        section('downloadPreferences'),
      ),
      wallpaperPreferences: WallpaperPreferences.fromJson(
        section('wallpaperPreferences'),
      ),
      shortcutPreferences: ShortcutPreferences.fromJson(
        section('shortcutPreferences'),
      ),
      networkPreferences: NetworkPreferences.fromJson(
        section('networkPreferences'),
      ),
      aiTranslationPreferences: AiTranslationPreferences.fromJson(
        ((json['aiTranslationPreferences'] as Map<Object?, Object?>?) ??
                const <Object?, Object?>{})
            .map(
              (Object? key, Object? value) => MapEntry(key.toString(), value),
            ),
      ),
      profileCollectionSort: _enumValue<ProfileCollectionSort>(
        ProfileCollectionSort.values,
        json['profileCollectionSort'],
        AppConfig.defaultProfileCollectionSort,
      ),
      lastPrimaryTabIndex: _primaryTabIndex(json['lastPrimaryTabIndex']),
      chineseConversionMode: _enumValue<ChineseConversionMode>(
        ChineseConversionMode.values,
        json['chineseConversionMode'],
        ChineseConversionMode.disabled,
      ),
    );
  }

  static AppThemePreference _readThemePreference(Object? raw) {
    final String value = (raw as String?)?.trim() ?? '';
    switch (value) {
      case 'light':
        return AppThemePreference.warmLight;
      case 'dark':
        return AppThemePreference.warmDark;
    }
    return _enumValue<AppThemePreference>(
      AppThemePreference.values,
      value,
      AppThemePreference.system,
    );
  }

  final AppThemePreference themePreference;
  final ReaderPreferences readerPreferences;
  final DownloadPreferences downloadPreferences;
  final WallpaperPreferences wallpaperPreferences;
  final ShortcutPreferences shortcutPreferences;
  final AiTranslationPreferences aiTranslationPreferences;
  final NetworkPreferences networkPreferences;
  final ProfileCollectionSort profileCollectionSort;
  final int lastPrimaryTabIndex;
  final ChineseConversionMode chineseConversionMode;

  ThemeMode get materialThemeMode => switch (themePreference) {
    AppThemePreference.system => ThemeMode.system,
    AppThemePreference.pureBlack ||
    AppThemePreference.warmDark => ThemeMode.dark,
    _ => ThemeMode.light,
  };

  ThemeData buildLightTheme() => switch (themePreference) {
    AppThemePreference.warmLight => AppTheme.buildWarmLightTheme(),
    AppThemePreference.lightOrange => AppTheme.buildLightOrangeTheme(),
    AppThemePreference.softGreen => AppTheme.buildSoftGreenTheme(),
    AppThemePreference.bluePink => AppTheme.buildBluePinkTheme(),
    AppThemePreference.lightBlueGreen => AppTheme.buildLightBlueGreenTheme(),
    _ => AppTheme.buildPureWhiteTheme(),
  };

  ThemeData buildDarkTheme() => themePreference == AppThemePreference.warmDark
      ? AppTheme.buildWarmDarkTheme()
      : AppTheme.buildPureBlackTheme();

  AppPreferences copyWith({
    AppThemePreference? themePreference,
    ReaderPreferences? readerPreferences,
    DownloadPreferences? downloadPreferences,
    WallpaperPreferences? wallpaperPreferences,
    ShortcutPreferences? shortcutPreferences,
    AiTranslationPreferences? aiTranslationPreferences,
    NetworkPreferences? networkPreferences,
    ProfileCollectionSort? profileCollectionSort,
    int? lastPrimaryTabIndex,
    ChineseConversionMode? chineseConversionMode,
  }) {
    return AppPreferences(
      themePreference: themePreference ?? this.themePreference,
      readerPreferences: readerPreferences ?? this.readerPreferences,
      downloadPreferences: downloadPreferences ?? this.downloadPreferences,
      wallpaperPreferences: wallpaperPreferences ?? this.wallpaperPreferences,
      shortcutPreferences: shortcutPreferences ?? this.shortcutPreferences,
      aiTranslationPreferences:
          aiTranslationPreferences ?? this.aiTranslationPreferences,
      networkPreferences: networkPreferences ?? this.networkPreferences,
      profileCollectionSort:
          profileCollectionSort ?? this.profileCollectionSort,
      lastPrimaryTabIndex: lastPrimaryTabIndex ?? this.lastPrimaryTabIndex,
      chineseConversionMode:
          chineseConversionMode ?? this.chineseConversionMode,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'themePreference': themePreference.name,
      'readerPreferences': readerPreferences.toJson(),
      'downloadPreferences': downloadPreferences.toJson(),
      'wallpaperPreferences': wallpaperPreferences.toJson(),
      'shortcutPreferences': shortcutPreferences.toJson(),
      'aiTranslationPreferences': aiTranslationPreferences.toJson(),
      'networkPreferences': networkPreferences.toJson(),
      'profileCollectionSort': profileCollectionSort.name,
      'lastPrimaryTabIndex': lastPrimaryTabIndex,
      'chineseConversionMode': chineseConversionMode.name,
    };
  }
}
