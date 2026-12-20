import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:opencc_t2s/opencc_t2s.dart';
import 'package:reader/config/app_config.dart';
import 'package:reader/models/app_preferences.dart';
import 'package:reader/models/manga_translation_result.dart';
import 'package:reader/models/page_models.dart';
import 'package:reader/services/desktop_page_extractor.dart';
import 'package:reader/services/image_cache.dart';
import 'package:reader/services/local_comic.dart';
import 'package:reader/services/manga_translation_cache_store.dart';
import 'package:reader/services/site_html_page_loader.dart';
import 'package:reader/services/site_session.dart';
import 'package:reader/utils/platform_capabilities.dart';

class MangaTranslationException implements Exception {
  const MangaTranslationException(this.message);

  final String message;

  @override
  String toString() => message;
}

enum MangaPageLiveStatus { idle, loading, completed, error }

/// 单页全局实时翻译状态（由 [MangaTranslationService] 统一维护，跨翻页不丢失）。
@immutable
class MangaPageLiveState {
  const MangaPageLiveState({
    this.status = MangaPageLiveStatus.idle,
    this.translatedText,
    this.errorMessage,
    this.record,
  });

  final MangaPageLiveStatus status;
  final String? translatedText;
  final String? errorMessage;
  final MangaTranslationRecord? record;

  bool get isLoading => status == MangaPageLiveStatus.loading;
}

class _PageLiveStateNotifier extends ValueNotifier<MangaPageLiveState> {
  _PageLiveStateNotifier(super._value);

  bool get isWatched => hasListeners;
}

typedef DebugStreamingTranslationOverride =
    Future<MangaTranslationRecord> Function({
      required String comicPathKey,
      required String comicTitle,
      required String chapterPathKey,
      required String chapterTitle,
      required int pageIndex,
      required String imageUrl,
      required AiTranslationPreferences preferences,
      required MangaTranslationRequestSource source,
      required void Function(String partial) onPartialText,
    });

class MangaTranslationService {
  MangaTranslationService._();

  static final MangaTranslationService instance = MangaTranslationService._();

  static const Duration _requestTimeout = Duration(seconds: 60);
  static const Duration _prefetchFailureCooldown = Duration(minutes: 15);
  static const int _maxMemoryCacheEntries = 200;
  static const int _maxIdleNotifiers = 400;
  static final T2SConverter _t2sConverter = T2SConverter();

  @visibleForTesting
  DebugStreamingTranslationOverride? debugStreamingOverride;

  /// 判断当前目标语言是否要求输出标准简体中文。
  static bool prefersSimplifiedChinese(String targetLanguage) {
    final String normalized = targetLanguage.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (normalized.contains('繁') ||
        normalized.contains('traditional') ||
        normalized.contains('zh-tw') ||
        normalized.contains('zh_tw') ||
        normalized.contains('zh-hk') ||
        normalized.contains('zh_hk') ||
        normalized.contains('zh-hant') ||
        normalized.contains('zh_hant')) {
      return false;
    }
    return normalized.contains('简') ||
        normalized == '中文' ||
        normalized == '汉语' ||
        normalized == 'chinese' ||
        normalized.contains('simplified') ||
        normalized.contains('zh-cn') ||
        normalized.contains('zh_cn') ||
        normalized.contains('zh-hans') ||
        normalized.contains('zh_hans');
  }

  /// 当目标语言为简体中文时，用内置 OpenCC 做毫秒级繁转简兜底（保留非中文/繁体目标原样）。
  static String convertTextForTargetLanguage(
    String text, {
    required String targetLanguage,
  }) {
    if (text.isEmpty || !prefersSimplifiedChinese(targetLanguage)) {
      return text;
    }
    return _t2sConverter.convert(text);
  }

  /// 本次 App 运行期间实际发出的大模型翻译请求次数（命中缓存不计入）。
  final ValueNotifier<int> sessionRequestCount = ValueNotifier<int>(0);

  final LinkedHashMap<String, MangaTranslationRecord> _memoryCache =
      LinkedHashMap<String, MangaTranslationRecord>();
  final LinkedHashMap<String, _PageLiveStateNotifier> _pageNotifiers =
      LinkedHashMap<String, _PageLiveStateNotifier>();
  final Map<String, Future<MangaTranslationRecord>> _inFlight =
      <String, Future<MangaTranslationRecord>>{};
  final Map<String, int> _keyGenerations = <String, int>{};
  final Map<String, DateTime> _prefetchFailedUntil = <String, DateTime>{};
  final Map<String, _StructuredFormatMode> _endpointFormatModes =
      <String, _StructuredFormatMode>{};
  final Set<String> _unsupportedStreamUsageKeys = <String>{};
  final Set<String> _unsupportedThinkingKeys = <String>{};
  final Queue<_PrefetchTask> _prefetchQueue = Queue<_PrefetchTask>();
  final Set<String> _queuedPrefetchKeys = <String>{};
  int _activePrefetchCount = 0;
  int _prefetchSessionToken = 0;
  int _prefetchConcurrencyLimit =
      AiTranslationPreferences.defaultPrefetchConcurrency;

  String _normalizedTargetLanguage(AiTranslationPreferences preferences) {
    final String value = preferences.targetLanguage.trim();
    return value.isEmpty
        ? AiTranslationPreferences.defaultTargetLanguage
        : value;
  }

  String _memoryKey({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) {
    final String lang = _normalizedTargetLanguage(preferences);
    final String normalizedChapter = chapterPathKey.trim();
    if (normalizedChapter.isNotEmpty && pageIndex >= 0) {
      return '$normalizedChapter#$pageIndex|$lang';
    }
    return '${imageUrl.trim()}|$lang';
  }

  int _bumpGeneration(String key) {
    final int next = (_keyGenerations[key] ?? 0) + 1;
    _keyGenerations[key] = next;
    return next;
  }

  bool _isCurrentGeneration(String key, int gen) =>
      (_keyGenerations[key] ?? 0) == gen;

  bool _isPrefetchCoolingDown(String memoryKey) {
    final DateTime? until = _prefetchFailedUntil[memoryKey];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      _prefetchFailedUntil.remove(memoryKey);
      return false;
    }
    return true;
  }

  _PageLiveStateNotifier _notifierForKey(String key) {
    final _PageLiveStateNotifier? existing = _pageNotifiers.remove(key);
    if (existing != null) {
      _pageNotifiers[key] = existing;
      if (existing.value.status == MangaPageLiveStatus.idle) {
        if (_inFlight.containsKey(key)) {
          existing.value = const MangaPageLiveState(
            status: MangaPageLiveStatus.loading,
          );
        } else {
          final MangaTranslationRecord? mem = _memoryCache[key];
          if (mem != null) {
            existing.value = MangaPageLiveState(
              status: MangaPageLiveStatus.completed,
              translatedText: mem.translatedText,
              record: mem,
            );
          }
        }
      }
      return existing;
    }

    final MangaPageLiveState initial;
    if (_inFlight.containsKey(key)) {
      initial = const MangaPageLiveState(status: MangaPageLiveStatus.loading);
    } else {
      final MangaTranslationRecord? mem = _memoryCache[key];
      if (mem != null) {
        initial = MangaPageLiveState(
          status: MangaPageLiveStatus.completed,
          translatedText: mem.translatedText,
          record: mem,
        );
      } else {
        initial = const MangaPageLiveState();
      }
    }

    final _PageLiveStateNotifier created = _PageLiveStateNotifier(initial);
    _pageNotifiers[key] = created;
    _pruneIdleNotifiers();
    return created;
  }

  void _pruneIdleNotifiers() {
    if (_pageNotifiers.length <= _maxIdleNotifiers) return;
    final List<String> removable = <String>[];
    for (final MapEntry<String, _PageLiveStateNotifier> entry
        in _pageNotifiers.entries) {
      if (_pageNotifiers.length - removable.length <= _maxIdleNotifiers) {
        break;
      }
      if (!entry.value.isWatched &&
          !entry.value.value.isLoading &&
          !_inFlight.containsKey(entry.key)) {
        removable.add(entry.key);
      }
    }
    for (final String key in removable) {
      _pageNotifiers.remove(key)?.dispose();
    }
  }

  /// 获取某页的全局实时翻译状态（跨翻页、跨组件持久保持重翻进度与最新译文）。
  ValueListenable<MangaPageLiveState> watchPageState({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) {
    final String key = _memoryKey(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    return _notifierForKey(key);
  }

  /// 同步查询 L1 内存缓存中的最新成功记录（若该页正在重翻中则返回 null）。
  MangaTranslationRecord? cachedMemoryRecord({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) {
    final String key = _memoryKey(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    if (_inFlight.containsKey(key)) return null;
    final MangaTranslationRecord? value = _memoryCache.remove(key);
    if (value != null) {
      _memoryCache[key] = value;
    }
    return value;
  }

  String? cachedMemoryTranslation({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) {
    return cachedMemoryRecord(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    )?.translatedText;
  }

  @visibleForTesting
  void seedMemoryCacheForTest({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
    required String translatedText,
    int id = 1,
  }) {
    final String key = _memoryKey(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    final MangaTranslationRecord record = MangaTranslationRecord(
      id: id,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      source: MangaTranslationRequestSource.foreground,
      outcome: MangaTranslationRequestOutcome.success,
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      model: preferences.model.trim(),
      targetLanguage: _normalizedTargetLanguage(preferences),
      formatMode: 'jsonObject',
      imageBytes: 0,
      elapsedMs: 100,
      hasServerUsage: false,
      promptTokens: 0,
      cachedPromptTokens: 0,
      completionTokens: 0,
      reasoningTokens: 0,
      reasoningChars: 0,
      outputChars: translatedText.length,
      translatedText: translatedText,
    );
    _putMemoryCache(key, record);
    _notifierForKey(key).value = MangaPageLiveState(
      status: MangaPageLiveStatus.completed,
      translatedText: translatedText,
      record: record,
    );
  }

  @visibleForTesting
  void resetStateForTest() {
    cancelPrefetch();
    debugStreamingOverride = null;
    _memoryCache.clear();
    _inFlight.clear();
    _keyGenerations.clear();
    _prefetchFailedUntil.clear();
    _endpointFormatModes.clear();
    _unsupportedStreamUsageKeys.clear();
    _unsupportedThinkingKeys.clear();
    sessionRequestCount.value = 0;
    for (final ValueNotifier<MangaPageLiveState> notifier
        in _pageNotifiers.values) {
      notifier.dispose();
    }
    _pageNotifiers.clear();
  }

  /// 查询 L1 内存 + L2 SQLite 最新成功记录，并自动同步该页全局状态。
  ///
  /// 若该页正在进行中的任务（如刚才点了「重新翻译」后切页又切回），直接返回 null，
  /// 绝不用旧缓存覆盖正在进行的重翻状态！
  Future<MangaTranslationRecord?> loadCachedRecord({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) async {
    final String key = _memoryKey(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    if (_inFlight.containsKey(key)) {
      return null;
    }
    final MangaTranslationRecord? memHit = cachedMemoryRecord(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    if (memHit != null) {
      _notifierForKey(key).value = MangaPageLiveState(
        status: MangaPageLiveStatus.completed,
        translatedText: memHit.translatedText,
        record: memHit,
      );
      return memHit;
    }

    final String normalizedChapter = chapterPathKey.trim();
    if (normalizedChapter.isEmpty || pageIndex < 0) {
      return null;
    }
    final int genBeforeRead = _keyGenerations[key] ?? 0;
    final MangaTranslationRecord? dbHit = await MangaTranslationCacheStore
        .instance
        .readLatestSuccess(
          chapterPathKey: normalizedChapter,
          pageIndex: pageIndex,
          targetLanguage: _normalizedTargetLanguage(preferences),
        );
    // 若在查询 SQLite 期间该页已启动新请求或重翻，绝不覆盖实时状态。
    if (_inFlight.containsKey(key) ||
        !_isCurrentGeneration(key, genBeforeRead)) {
      return null;
    }
    if (dbHit != null) {
      _putMemoryCache(key, dbHit);
      _notifierForKey(key).value = MangaPageLiveState(
        status: MangaPageLiveStatus.completed,
        translatedText: dbHit.translatedText,
        record: dbHit,
      );
    }
    return dbHit;
  }

  Future<String?> readCachedTranslation({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) async {
    final MangaTranslationRecord? hit = await loadCachedRecord(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    return hit?.translatedText;
  }

  Future<void> clearAllCache() async {
    cancelPrefetch();
    _memoryCache.clear();
    _prefetchFailedUntil.clear();
    for (final MapEntry<String, ValueNotifier<MangaPageLiveState>> entry
        in _pageNotifiers.entries) {
      _bumpGeneration(entry.key);
      if (!entry.value.value.isLoading) {
        entry.value.value = const MangaPageLiveState();
      }
    }
    await MangaTranslationCacheStore.instance.clearAll();
  }

  /// 发起（或复用已在进行中的）前台页面流式翻译，实时驱动 [watchPageState]。
  ///
  /// - `forceRefresh: true` 时立即在同步阶段驱逐旧缓存并将全局状态切为 `loading`，
  ///   即使中途切到下一页再切回来，看到的也是实时重翻进度与最终新译文，绝不退回旧结果。
  /// - `_inFlight[key]` 在任何 `await` 之前原子登记，彻底消除与预翻译的并发竞态双发。
  Future<MangaTranslationRecord> requestPageTranslation({
    required String comicPathKey,
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
    String comicTitle = '',
    String chapterTitle = '',
    String referer = '',
    bool forceRefresh = false,
  }) {
    if (!preferences.isConfigured) {
      final ValueNotifier<MangaPageLiveState> notifier = _notifierForKey(
        _memoryKey(
          chapterPathKey: chapterPathKey,
          pageIndex: pageIndex,
          imageUrl: imageUrl,
          preferences: preferences,
        ),
      );
      const String msg = '请先配置大模型 Base URL、API Key 和模型名称';
      notifier.value = const MangaPageLiveState(
        status: MangaPageLiveStatus.error,
        errorMessage: msg,
      );
      return Future<MangaTranslationRecord>.error(
        const MangaTranslationException(msg),
      );
    }

    final String key = _memoryKey(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    final ValueNotifier<MangaPageLiveState> notifier = _notifierForKey(key);

    if (!forceRefresh) {
      final Future<MangaTranslationRecord>? existing = _inFlight[key];
      if (existing != null) {
        if (!notifier.value.isLoading) {
          notifier.value = MangaPageLiveState(
            status: MangaPageLiveStatus.loading,
            translatedText: notifier.value.translatedText,
          );
        }
        return existing;
      }
      final MangaTranslationRecord? mem = _memoryCache[key];
      if (mem != null) {
        notifier.value = MangaPageLiveState(
          status: MangaPageLiveStatus.completed,
          translatedText: mem.translatedText,
          record: mem,
        );
        return Future<MangaTranslationRecord>.value(mem);
      }
    } else {
      _prefetchFailedUntil.remove(key);
      _memoryCache.remove(key);
    }

    final int gen = _bumpGeneration(key);
    notifier.value = const MangaPageLiveState(
      status: MangaPageLiveStatus.loading,
    );

    final Completer<MangaTranslationRecord> completer =
        Completer<MangaTranslationRecord>();
    // 原子登记 _inFlight（早于一切异步操作），杜绝预翻译/翻页竞态双发。
    _inFlight[key] = completer.future;

    unawaited(() async {
      try {
        if (!forceRefresh) {
          final String normalizedChapter = chapterPathKey.trim();
          if (normalizedChapter.isNotEmpty && pageIndex >= 0) {
            final MangaTranslationRecord? dbHit =
                await MangaTranslationCacheStore.instance.readLatestSuccess(
                  chapterPathKey: normalizedChapter,
                  pageIndex: pageIndex,
                  targetLanguage: _normalizedTargetLanguage(preferences),
                );
            if (dbHit != null) {
              if (_isCurrentGeneration(key, gen)) {
                _putMemoryCache(key, dbHit);
                notifier.value = MangaPageLiveState(
                  status: MangaPageLiveStatus.completed,
                  translatedText: dbHit.translatedText,
                  record: dbHit,
                );
              }
              if (!completer.isCompleted) {
                completer.complete(dbHit);
              }
              return;
            }
          }
        }

        final MangaTranslationRequestSource reqSource = forceRefresh
            ? MangaTranslationRequestSource.manualRetry
            : MangaTranslationRequestSource.foreground;

        final DebugStreamingTranslationOverride? override =
            debugStreamingOverride;
        final MangaTranslationRecord savedRecord = override != null
            ? await override(
                comicPathKey: comicPathKey,
                comicTitle: comicTitle,
                chapterPathKey: chapterPathKey,
                chapterTitle: chapterTitle,
                pageIndex: pageIndex,
                imageUrl: imageUrl,
                preferences: preferences,
                source: reqSource,
                onPartialText: (String partial) {
                  if (_isCurrentGeneration(key, gen)) {
                    notifier.value = MangaPageLiveState(
                      status: MangaPageLiveStatus.loading,
                      translatedText: partial,
                    );
                  }
                },
              )
            : await _executeStreamingRequest(
                comicPathKey: comicPathKey,
                comicTitle: comicTitle,
                chapterPathKey: chapterPathKey,
                chapterTitle: chapterTitle,
                pageIndex: pageIndex,
                imageUrl: imageUrl,
                preferences: preferences,
                source: reqSource,
                referer: referer,
                onPartialText: (String partial) {
                  if (_isCurrentGeneration(key, gen)) {
                    notifier.value = MangaPageLiveState(
                      status: MangaPageLiveStatus.loading,
                      translatedText: partial,
                    );
                  }
                },
              );

        _prefetchFailedUntil.remove(key);
        if (_isCurrentGeneration(key, gen)) {
          _putMemoryCache(key, savedRecord);
          notifier.value = MangaPageLiveState(
            status: MangaPageLiveStatus.completed,
            translatedText: savedRecord.translatedText,
            record: savedRecord,
          );
        }
        if (!completer.isCompleted) {
          completer.complete(savedRecord);
        }
      } catch (error, stackTrace) {
        if (_isCurrentGeneration(key, gen)) {
          notifier.value = MangaPageLiveState(
            status: MangaPageLiveStatus.error,
            errorMessage: error.toString(),
          );
        }
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
          unawaited(completer.future.then<void>((_) {}, onError: (_) {}));
        }
      } finally {
        if (identical(_inFlight[key], completer.future)) {
          _inFlight.remove(key)?.ignore();
        }
      }
    }());

    return completer.future;
  }

  /// 取消所有尚未开始的后台预翻译任务（切章、退出阅读页或关闭开关时调用）。
  void cancelPrefetch() {
    _prefetchSessionToken += 1;
    _prefetchQueue.clear();
    _queuedPrefetchKeys.clear();
  }

  /// 开启新的预翻译会话并入队目标页，以有界并发数异步执行。
  int startPrefetchSession({
    required List<({int pageIndex, String imageUrl})> targets,
    required String comicPathKey,
    required String chapterPathKey,
    required AiTranslationPreferences preferences,
    String comicTitle = '',
    String chapterTitle = '',
    String referer = '',
  }) {
    if (!preferences.enabled ||
        !preferences.isConfigured ||
        preferences.prefetchMode == AiTranslationPrefetchMode.disabled) {
      cancelPrefetch();
      return _prefetchSessionToken;
    }

    _prefetchSessionToken += 1;
    final int sessionToken = _prefetchSessionToken;
    _prefetchQueue.clear();
    _queuedPrefetchKeys.clear();
    _prefetchConcurrencyLimit = preferences.prefetchConcurrency.clamp(1, 5);

    _enqueueTargets(
      sessionToken: sessionToken,
      targets: targets,
      comicPathKey: comicPathKey,
      comicTitle: comicTitle,
      chapterPathKey: chapterPathKey,
      chapterTitle: chapterTitle,
      preferences: preferences,
      referer: referer,
    );
    _pumpPrefetchQueue();
    return sessionToken;
  }

  /// 向当前活跃的预翻译会话追加目标页（不清空已有队列，若会话已失效则忽略）。
  void appendPrefetchTargets({
    required int sessionToken,
    required List<({int pageIndex, String imageUrl})> targets,
    required String comicPathKey,
    required String chapterPathKey,
    required AiTranslationPreferences preferences,
    String comicTitle = '',
    String chapterTitle = '',
    String referer = '',
  }) {
    if (sessionToken != _prefetchSessionToken ||
        !preferences.enabled ||
        !preferences.isConfigured ||
        preferences.prefetchMode == AiTranslationPrefetchMode.disabled ||
        targets.isEmpty) {
      return;
    }
    _prefetchConcurrencyLimit = preferences.prefetchConcurrency.clamp(1, 5);
    _enqueueTargets(
      sessionToken: sessionToken,
      targets: targets,
      comicPathKey: comicPathKey,
      comicTitle: comicTitle,
      chapterPathKey: chapterPathKey,
      chapterTitle: chapterTitle,
      preferences: preferences,
      referer: referer,
    );
    _pumpPrefetchQueue();
  }

  /// 静默加载下一章的阅读页数据，供「按章 +1/+2 章」跨章预翻译使用。
  Future<ReaderPageData?> loadChapterForPrefetch(
    String href, {
    Uri? currentUri,
  }) async {
    final String trimmed = href.trim();
    if (trimmed.isEmpty || isLocalComic(trimmed)) {
      return null;
    }
    try {
      final Uri targetUri = AppConfig.resolveNavigationUri(
        trimmed,
        currentUri: currentUri,
      );
      final SitePage page = PlatformCapabilities.supportsDesktopWebView
          ? await DesktopPageExtractor.instance.loadPage(targetUri)
          : await SiteHtmlPageLoader.instance.loadPage(
              targetUri,
              authScope: SiteSession.instance.authScope,
            );
      return page is ReaderPageData && page.imageUrls.isNotEmpty ? page : null;
    } catch (_) {
      return null;
    }
  }

  void _enqueueTargets({
    required int sessionToken,
    required List<({int pageIndex, String imageUrl})> targets,
    required String comicPathKey,
    required String comicTitle,
    required String chapterPathKey,
    required String chapterTitle,
    required AiTranslationPreferences preferences,
    required String referer,
  }) {
    for (final ({int pageIndex, String imageUrl}) target in targets) {
      final String url = target.imageUrl.trim();
      if (url.isEmpty || target.pageIndex < 0) continue;
      final String key = _memoryKey(
        chapterPathKey: chapterPathKey,
        pageIndex: target.pageIndex,
        imageUrl: url,
        preferences: preferences,
      );
      if (_memoryCache.containsKey(key) ||
          _inFlight.containsKey(key) ||
          _isPrefetchCoolingDown(key) ||
          !_queuedPrefetchKeys.add(key)) {
        continue;
      }
      _prefetchQueue.addLast(
        _PrefetchTask(
          sessionToken: sessionToken,
          memoryKey: key,
          comicPathKey: comicPathKey,
          comicTitle: comicTitle,
          chapterPathKey: chapterPathKey,
          chapterTitle: chapterTitle,
          pageIndex: target.pageIndex,
          imageUrl: url,
          preferences: preferences,
          referer: referer,
        ),
      );
    }
  }

  void _pumpPrefetchQueue() {
    while (_activePrefetchCount < _prefetchConcurrencyLimit &&
        _prefetchQueue.isNotEmpty) {
      final _PrefetchTask task = _prefetchQueue.removeFirst();
      _queuedPrefetchKeys.remove(task.memoryKey);
      if (task.sessionToken != _prefetchSessionToken) {
        continue;
      }
      if (_memoryCache.containsKey(task.memoryKey) ||
          _inFlight.containsKey(task.memoryKey) ||
          _isPrefetchCoolingDown(task.memoryKey)) {
        continue;
      }
      _activePrefetchCount += 1;
      unawaited(_runPrefetchTask(task));
    }
  }

  Future<void> _runPrefetchTask(_PrefetchTask task) async {
    try {
      if (task.sessionToken != _prefetchSessionToken ||
          _memoryCache.containsKey(task.memoryKey) ||
          _inFlight.containsKey(task.memoryKey) ||
          _isPrefetchCoolingDown(task.memoryKey)) {
        return;
      }
      await translatePage(
        comicPathKey: task.comicPathKey,
        comicTitle: task.comicTitle,
        chapterPathKey: task.chapterPathKey,
        chapterTitle: task.chapterTitle,
        pageIndex: task.pageIndex,
        imageUrl: task.imageUrl,
        preferences: task.preferences,
        referer: task.referer,
      );
    } catch (_) {
      // 预翻译失败后加入 15 分钟冷却表，防止翻页时反复重试烧 Token。
      _prefetchFailedUntil[task.memoryKey] = DateTime.now().add(
        _prefetchFailureCooldown,
      );
    } finally {
      _activePrefetchCount = (_activePrefetchCount - 1).clamp(0, 100);
      _pumpPrefetchQueue();
    }
  }

  /// 后台非流式预翻译（同样在任何 `await` 前原子登记 `_inFlight`，并同步更新页面实时状态）。
  Future<String> translatePage({
    required String comicPathKey,
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
    String comicTitle = '',
    String chapterTitle = '',
    String referer = '',
    bool forceRefresh = false,
  }) async {
    if (!preferences.isConfigured) {
      throw const MangaTranslationException('请先配置大模型 Base URL、API Key 和模型名称');
    }
    final String key = _memoryKey(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    if (!forceRefresh) {
      final Future<MangaTranslationRecord>? existing = _inFlight[key];
      if (existing != null) {
        return (await existing).translatedText;
      }
      final MangaTranslationRecord? mem = _memoryCache[key];
      if (mem != null) {
        return mem.translatedText;
      }
    } else {
      _prefetchFailedUntil.remove(key);
      _memoryCache.remove(key);
    }

    final int gen = _bumpGeneration(key);
    final ValueNotifier<MangaPageLiveState>? watched = _pageNotifiers[key];
    if (watched != null) {
      watched.value = const MangaPageLiveState(
        status: MangaPageLiveStatus.loading,
      );
    }

    final Completer<MangaTranslationRecord> completer =
        Completer<MangaTranslationRecord>();
    _inFlight[key] = completer.future;

    try {
      if (!forceRefresh) {
        final String normalizedChapter = chapterPathKey.trim();
        if (normalizedChapter.isNotEmpty && pageIndex >= 0) {
          final MangaTranslationRecord? dbHit = await MangaTranslationCacheStore
              .instance
              .readLatestSuccess(
                chapterPathKey: normalizedChapter,
                pageIndex: pageIndex,
                targetLanguage: _normalizedTargetLanguage(preferences),
              );
          if (dbHit != null) {
            if (_isCurrentGeneration(key, gen)) {
              _putMemoryCache(key, dbHit);
              _pageNotifiers[key]?.value = MangaPageLiveState(
                status: MangaPageLiveStatus.completed,
                translatedText: dbHit.translatedText,
                record: dbHit,
              );
            }
            completer.complete(dbHit);
            return dbHit.translatedText;
          }
        }
      }

      final MangaTranslationRecord saved = await _runTranslation(
        comicPathKey: comicPathKey,
        comicTitle: comicTitle,
        chapterPathKey: chapterPathKey,
        chapterTitle: chapterTitle,
        pageIndex: pageIndex,
        imageUrl: imageUrl,
        preferences: preferences,
        referer: referer,
      );
      _prefetchFailedUntil.remove(key);
      if (_isCurrentGeneration(key, gen)) {
        _putMemoryCache(key, saved);
        _pageNotifiers[key]?.value = MangaPageLiveState(
          status: MangaPageLiveStatus.completed,
          translatedText: saved.translatedText,
          record: saved,
        );
      }
      completer.complete(saved);
      return saved.translatedText;
    } catch (error, stackTrace) {
      if (_isCurrentGeneration(key, gen)) {
        final _PageLiveStateNotifier? curNotifier = _pageNotifiers[key];
        if (curNotifier != null) {
          curNotifier.value = curNotifier.isWatched
              ? MangaPageLiveState(
                  status: MangaPageLiveStatus.error,
                  errorMessage: error.toString(),
                )
              : const MangaPageLiveState();
        }
      }
      completer.completeError(error, stackTrace);
      unawaited(completer.future.then<void>((_) {}, onError: (_) {}));
      rethrow;
    } finally {
      if (identical(_inFlight[key], completer.future)) {
        _inFlight.remove(key)?.ignore();
      }
    }
  }

  String _formatEndpointKey(
    Uri endpoint,
    AiTranslationPreferences preferences,
  ) {
    return '${endpoint.toString()}|${preferences.model.trim()}';
  }

  _StructuredFormatMode _nextDowngradedMode(_StructuredFormatMode current) {
    switch (current) {
      case _StructuredFormatMode.jsonSchema:
        return _StructuredFormatMode.jsonObject;
      case _StructuredFormatMode.jsonObject:
      case _StructuredFormatMode.none:
        return _StructuredFormatMode.none;
    }
  }

  bool _isResponseFormatUnsupported(
    int statusCode,
    String responseBody,
    String detail,
  ) {
    if (statusCode != 400 && statusCode != 422) {
      return false;
    }
    final String lower = '$detail $responseBody'.toLowerCase();
    if (lower.contains('response_format') ||
        lower.contains('json_schema') ||
        lower.contains('json_object')) {
      return true;
    }
    return lower.contains('schema') &&
        (lower.contains('support') ||
            lower.contains('invalid') ||
            lower.contains('unknown') ||
            lower.contains('unrecognized') ||
            lower.contains('extra'));
  }

  bool _isStreamOptionsUnsupported(
    int statusCode,
    String responseBody,
    String detail,
  ) {
    if (statusCode != 400 && statusCode != 422) {
      return false;
    }
    final String lower = '$detail $responseBody'.toLowerCase();
    return lower.contains('stream_options') || lower.contains('include_usage');
  }

  bool _isThinkingOptionsUnsupported(
    int statusCode,
    String responseBody,
    String detail,
  ) {
    if (statusCode != 400 && statusCode != 422) {
      return false;
    }
    final String lower = '$detail $responseBody'.toLowerCase();
    return lower.contains('thinking') || lower.contains('reasoning_effort');
  }

  @visibleForTesting
  static Map<String, Object?> buildThinkingPayloadFields(
    AiTranslationThinkingMode mode,
  ) {
    switch (mode) {
      case AiTranslationThinkingMode.auto:
        return const <String, Object?>{};
      case AiTranslationThinkingMode.disabled:
        return const <String, Object?>{
          'thinking': <String, Object?>{'type': 'disabled'},
        };
      case AiTranslationThinkingMode.low:
        return const <String, Object?>{'reasoning_effort': 'low'};
      case AiTranslationThinkingMode.high:
        return const <String, Object?>{'reasoning_effort': 'high'};
    }
  }

  String _canonicalizeOutput(String raw, {required String targetLanguage}) {
    final MangaTranslationDocument doc = MangaTranslationDocument.parseFinal(
      raw,
    );
    if (doc.isStructured) {
      if (!prefersSimplifiedChinese(targetLanguage)) {
        return doc.toCanonicalJson();
      }
      final MangaTranslationDocument normalizedDoc = MangaTranslationDocument(
        items: doc.items
            .map(
              (MangaTranslationItem item) => MangaTranslationItem(
                type: item.type,
                text: convertTextForTargetLanguage(
                  item.text,
                  targetLanguage: targetLanguage,
                ),
              ),
            )
            .toList(growable: false),
        isStructured: true,
        isComplete: doc.isComplete,
      );
      return normalizedDoc.toCanonicalJson();
    }
    return convertTextForTargetLanguage(
      raw.trim(),
      targetLanguage: targetLanguage,
    );
  }

  Future<MangaTranslationRecord> _executeStreamingRequest({
    required String comicPathKey,
    required String comicTitle,
    required String chapterPathKey,
    required String chapterTitle,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
    required MangaTranslationRequestSource source,
    required String referer,
    required void Function(String partial) onPartialText,
  }) async {
    final Uint8List imageBytes = await _loadImageBytes(
      imageUrl,
      referer: referer,
    );
    if (imageBytes.isEmpty) {
      throw const MangaTranslationException('无法读取当前漫画图片内容');
    }

    final Uri endpoint = _resolveChatCompletionsUri(preferences.baseUrl);
    final String apiKey = preferences.apiKey.trim();
    final String formatKey = _formatEndpointKey(endpoint, preferences);
    final String thinkingKey = '$formatKey|${preferences.thinkingMode.name}';
    final String targetLang = _normalizedTargetLanguage(preferences);
    _StructuredFormatMode mode =
        _endpointFormatModes[formatKey] ?? _StructuredFormatMode.jsonSchema;
    bool includeStreamUsage = !_unsupportedStreamUsageKeys.contains(formatKey);
    bool includeThinking =
        preferences.thinkingMode != AiTranslationThinkingMode.auto &&
        !_unsupportedThinkingKeys.contains(thinkingKey);

    while (true) {
      try {
        final MangaTranslationRecord saved = await _sendStreamingHttp(
          endpoint: endpoint,
          apiKey: apiKey,
          payload: _buildImagePayload(
            imageBytes: imageBytes,
            preferences: preferences,
            stream: true,
            includeStreamUsage: includeStreamUsage,
            includeThinking: includeThinking,
            formatMode: mode,
          ),
          source: source,
          comicPathKey: comicPathKey,
          comicTitle: comicTitle,
          chapterPathKey: chapterPathKey,
          chapterTitle: chapterTitle,
          pageIndex: pageIndex,
          modelName: preferences.model.trim(),
          targetLanguage: targetLang,
          formatModeName: mode.name,
          imageByteLength: imageBytes.length,
          allowFormatDowngrade: mode != _StructuredFormatMode.none,
          allowStreamOptionsDowngrade: includeStreamUsage,
          allowThinkingDowngrade: includeThinking,
          onPartialText: onPartialText,
        );
        _endpointFormatModes[formatKey] = mode;
        onPartialText(saved.translatedText);
        return saved;
      } on _ThinkingOptionsUnsupportedException {
        includeThinking = false;
        _unsupportedThinkingKeys.add(thinkingKey);
      } on _StreamOptionsUnsupportedException {
        includeStreamUsage = false;
        _unsupportedStreamUsageKeys.add(formatKey);
      } on _ResponseFormatUnsupportedException {
        if (mode == _StructuredFormatMode.none) {
          rethrow;
        }
        mode = _nextDowngradedMode(mode);
        _endpointFormatModes[formatKey] = mode;
      }
    }
  }

  Future<MangaTranslationRecord> _sendStreamingHttp({
    required Uri endpoint,
    required String apiKey,
    required Map<String, Object?> payload,
    required MangaTranslationRequestSource source,
    required String comicPathKey,
    required String comicTitle,
    required String chapterPathKey,
    required String chapterTitle,
    required int pageIndex,
    required String modelName,
    required String targetLanguage,
    required String formatModeName,
    required int imageByteLength,
    required bool allowFormatDowngrade,
    required bool allowStreamOptionsDowngrade,
    required bool allowThinkingDowngrade,
    required void Function(String partial) onPartialText,
  }) async {
    final http.Client client = http.Client();
    final StringBuffer accumulated = StringBuffer();
    final StringBuffer reasoningPreviewBuf = StringBuffer();
    final StringBuffer rawFallback = StringBuffer();
    final Stopwatch stopwatch = Stopwatch()..start();
    int reasoningChars = 0;
    MangaTranslationServerUsage? serverUsage;
    bool sawSseEvent = false;

    Future<MangaTranslationRecord> persistRecord(
      MangaTranslationRequestOutcome outcome, {
      String canonicalText = '',
      String errorText = '',
    }) {
      stopwatch.stop();
      return MangaTranslationCacheStore.instance.insertRecord(
        MangaTranslationRecord(
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          source: source,
          outcome: outcome,
          comicPathKey: comicPathKey,
          comicTitle: comicTitle,
          chapterPathKey: chapterPathKey,
          chapterTitle: chapterTitle,
          pageIndex: pageIndex,
          endpointHost: endpoint.host,
          model: modelName,
          targetLanguage: targetLanguage,
          formatMode: formatModeName,
          imageBytes: imageByteLength,
          elapsedMs: stopwatch.elapsedMilliseconds,
          hasServerUsage: serverUsage != null,
          promptTokens: serverUsage?.promptTokens ?? 0,
          cachedPromptTokens: serverUsage?.cachedPromptTokens ?? 0,
          completionTokens: serverUsage?.completionTokens ?? 0,
          reasoningTokens: serverUsage?.reasoningTokens ?? 0,
          reasoningChars: reasoningChars,
          outputChars: accumulated.length,
          translatedText: canonicalText,
          reasoningPreview: MangaTranslationCacheStore.clipPreview(
            reasoningPreviewBuf.toString(),
          ),
          errorDetail: MangaTranslationCacheStore.clipPreview(errorText),
        ),
      );
    }

    try {
      sessionRequestCount.value += 1;
      final http.Request request = http.Request('POST', endpoint)
        ..headers['Content-Type'] = 'application/json'
        ..headers['Accept'] = 'text/event-stream, application/json'
        ..headers['Authorization'] = 'Bearer $apiKey'
        ..body = jsonEncode(payload);

      final http.StreamedResponse streamedResponse;
      try {
        streamedResponse = await client.send(request).timeout(_requestTimeout);
      } on TimeoutException {
        unawaited(
          persistRecord(
            MangaTranslationRequestOutcome.timeout,
            errorText: '建立连接超时',
          ),
        );
        throw const MangaTranslationException('请求超时，请检查网络或模型响应速度');
      } on SocketException catch (error) {
        unawaited(
          persistRecord(
            MangaTranslationRequestOutcome.error,
            errorText: '网络连接失败：${error.message}',
          ),
        );
        throw MangaTranslationException('网络连接失败：${error.message}');
      } catch (error) {
        unawaited(
          persistRecord(
            MangaTranslationRequestOutcome.error,
            errorText: '请求失败：$error',
          ),
        );
        throw MangaTranslationException('请求失败：$error');
      }

      if (streamedResponse.statusCode < 200 ||
          streamedResponse.statusCode >= 300) {
        final String errorBody = await streamedResponse.stream.bytesToString();
        final String detail = _extractErrorMessage(errorBody);
        if (allowThinkingDowngrade &&
            _isThinkingOptionsUnsupported(
              streamedResponse.statusCode,
              errorBody,
              detail,
            )) {
          if (sessionRequestCount.value > 0) {
            sessionRequestCount.value -= 1;
          }
          unawaited(
            persistRecord(
              MangaTranslationRequestOutcome.downgradeProbe,
              errorText:
                  'HTTP ${streamedResponse.statusCode} thinking 参数降级：$detail',
            ),
          );
          throw _ThinkingOptionsUnsupportedException(
            streamedResponse.statusCode,
            detail,
          );
        }
        if (allowStreamOptionsDowngrade &&
            _isStreamOptionsUnsupported(
              streamedResponse.statusCode,
              errorBody,
              detail,
            )) {
          if (sessionRequestCount.value > 0) {
            sessionRequestCount.value -= 1;
          }
          unawaited(
            persistRecord(
              MangaTranslationRequestOutcome.downgradeProbe,
              errorText:
                  'HTTP ${streamedResponse.statusCode} stream_options 降级：$detail',
            ),
          );
          throw _StreamOptionsUnsupportedException(
            streamedResponse.statusCode,
            detail,
          );
        }
        if (allowFormatDowngrade &&
            _isResponseFormatUnsupported(
              streamedResponse.statusCode,
              errorBody,
              detail,
            )) {
          if (sessionRequestCount.value > 0) {
            sessionRequestCount.value -= 1;
          }
          unawaited(
            persistRecord(
              MangaTranslationRequestOutcome.downgradeProbe,
              errorText:
                  'HTTP ${streamedResponse.statusCode} $formatModeName 降级：$detail',
            ),
          );
          throw _ResponseFormatUnsupportedException(
            streamedResponse.statusCode,
            detail,
          );
        }
        final String errMsg = detail.isEmpty
            ? '接口返回错误（HTTP ${streamedResponse.statusCode}）'
            : '接口错误（HTTP ${streamedResponse.statusCode}）：$detail';
        unawaited(
          persistRecord(
            MangaTranslationRequestOutcome.error,
            errorText: errMsg,
          ),
        );
        throw MangaTranslationException(errMsg);
      }

      final Stream<String> lines = streamedResponse.stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .timeout(_requestTimeout);

      try {
        await for (final String line in lines) {
          final String trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          if (trimmed.startsWith('data:')) {
            sawSseEvent = true;
            final String data = trimmed.substring(5).trim();
            if (data == '[DONE]') {
              break;
            }
            final _ParsedStreamChunk chunk = _parseStreamChunk(data);
            if (chunk.usage != null) {
              serverUsage = chunk.usage;
            }
            if (chunk.reasoningDelta.isNotEmpty) {
              reasoningChars += chunk.reasoningDelta.length;
              if (reasoningPreviewBuf.length < 520) {
                reasoningPreviewBuf.write(chunk.reasoningDelta);
              }
            }
            if (chunk.contentDelta.isNotEmpty) {
              accumulated.write(chunk.contentDelta);
              onPartialText(accumulated.toString());
            }
          } else if (!sawSseEvent) {
            rawFallback.writeln(line);
          }
        }
      } on TimeoutException {
        unawaited(
          persistRecord(
            MangaTranslationRequestOutcome.timeout,
            errorText: '翻译流式响应超时（60s）',
          ),
        );
        throw const MangaTranslationException('翻译流式响应超时，请重试');
      }

      if (!sawSseEvent && rawFallback.isNotEmpty) {
        final _ParsedNonStreamResult fallbackParsed;
        try {
          fallbackParsed = _parseNonStreamResponse(rawFallback.toString());
        } catch (error) {
          unawaited(
            persistRecord(
              MangaTranslationRequestOutcome.error,
              errorText: error.toString(),
            ),
          );
          rethrow;
        }
        serverUsage = fallbackParsed.usage ?? serverUsage;
        reasoningChars += fallbackParsed.reasoningChars;
        if (reasoningPreviewBuf.isEmpty &&
            fallbackParsed.reasoningPreview.isNotEmpty) {
          reasoningPreviewBuf.write(fallbackParsed.reasoningPreview);
        }
        accumulated.write(fallbackParsed.content);
        onPartialText(fallbackParsed.content);
      }

      final String rawText = accumulated.toString().trim();
      if (rawText.isEmpty) {
        unawaited(
          persistRecord(
            MangaTranslationRequestOutcome.empty,
            errorText: '模型返回了空内容（正文为空，可能被思考配额耗尽或格式冲突）',
          ),
        );
        throw const MangaTranslationException('模型返回了空内容');
      }
      final String canonical = _canonicalizeOutput(
        rawText,
        targetLanguage: targetLanguage,
      );
      return await persistRecord(
        MangaTranslationRequestOutcome.success,
        canonicalText: canonical,
      );
    } finally {
      client.close();
    }
  }

  Future<String> testConnection(AiTranslationPreferences preferences) async {
    if (!preferences.isConfigured) {
      throw const MangaTranslationException('请先填写完整的 Base URL、API Key 和模型名称');
    }
    final Uri endpoint = _resolveChatCompletionsUri(preferences.baseUrl);
    final Map<String, Object?> payload = <String, Object?>{
      'model': preferences.model.trim(),
      'messages': <Map<String, Object?>>[
        <String, Object?>{'role': 'user', 'content': '请只回复“连接成功”四个字。'},
      ],
      'max_tokens': 32,
      'temperature': 0,
    };
    final _ParsedNonStreamResult result = await _postChatCompletion(
      endpoint: endpoint,
      apiKey: preferences.apiKey.trim(),
      payload: payload,
      countAsTranslation: false,
    );
    return result.content;
  }

  Future<MangaTranslationRecord> _runTranslation({
    required String comicPathKey,
    required String comicTitle,
    required String chapterPathKey,
    required String chapterTitle,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
    required String referer,
  }) async {
    final Uint8List imageBytes = await _loadImageBytes(
      imageUrl,
      referer: referer,
    );
    if (imageBytes.isEmpty) {
      throw const MangaTranslationException('无法读取当前漫画图片内容');
    }
    final Uri endpoint = _resolveChatCompletionsUri(preferences.baseUrl);
    final String formatKey = _formatEndpointKey(endpoint, preferences);
    final String thinkingKey = '$formatKey|${preferences.thinkingMode.name}';
    final String targetLang = _normalizedTargetLanguage(preferences);
    _StructuredFormatMode mode =
        _endpointFormatModes[formatKey] ?? _StructuredFormatMode.jsonSchema;
    bool includeThinking =
        preferences.thinkingMode != AiTranslationThinkingMode.auto &&
        !_unsupportedThinkingKeys.contains(thinkingKey);

    while (true) {
      try {
        final _ParsedNonStreamResult parsed = await _postChatCompletion(
          endpoint: endpoint,
          apiKey: preferences.apiKey.trim(),
          payload: _buildImagePayload(
            imageBytes: imageBytes,
            preferences: preferences,
            stream: false,
            includeStreamUsage: false,
            includeThinking: includeThinking,
            formatMode: mode,
          ),
          countAsTranslation: true,
          comicPathKey: comicPathKey,
          comicTitle: comicTitle,
          chapterPathKey: chapterPathKey,
          chapterTitle: chapterTitle,
          pageIndex: pageIndex,
          modelName: preferences.model.trim(),
          targetLanguage: targetLang,
          formatModeName: mode.name,
          imageByteLength: imageBytes.length,
          allowFormatDowngrade: mode != _StructuredFormatMode.none,
          allowThinkingDowngrade: includeThinking,
        );
        _endpointFormatModes[formatKey] = mode;
        return parsed.savedRecord!;
      } on _ThinkingOptionsUnsupportedException {
        includeThinking = false;
        _unsupportedThinkingKeys.add(thinkingKey);
      } on _ResponseFormatUnsupportedException {
        if (mode == _StructuredFormatMode.none) {
          rethrow;
        }
        mode = _nextDowngradedMode(mode);
        _endpointFormatModes[formatKey] = mode;
      }
    }
  }

  Map<String, Object?>? _responseFormatFor(_StructuredFormatMode mode) {
    switch (mode) {
      case _StructuredFormatMode.jsonSchema:
        return <String, Object?>{
          'type': 'json_schema',
          'json_schema': <String, Object?>{
            'name': 'manga_page_translation',
            'strict': true,
            'schema': <String, Object?>{
              'type': 'object',
              'properties': <String, Object?>{
                'items': <String, Object?>{
                  'type': 'array',
                  'description': '按漫画实际分镜阅读顺序排列的所有文字条目；若画面无文字则返回空数组 []',
                  'items': <String, Object?>{
                    'type': 'object',
                    'properties': <String, Object?>{
                      'type': <String, Object?>{
                        'type': 'string',
                        'enum': <String>['dialogue', 'narration', 'sfx'],
                      },
                      'text': <String, Object?>{'type': 'string'},
                    },
                    'required': <String>['type', 'text'],
                    'additionalProperties': false,
                  },
                },
              },
              'required': <String>['items'],
              'additionalProperties': false,
            },
          },
        };
      case _StructuredFormatMode.jsonObject:
        return <String, Object?>{'type': 'json_object'};
      case _StructuredFormatMode.none:
        return null;
    }
  }

  Map<String, Object?> _buildImagePayload({
    required Uint8List imageBytes,
    required AiTranslationPreferences preferences,
    required bool stream,
    required bool includeStreamUsage,
    required bool includeThinking,
    required _StructuredFormatMode formatMode,
  }) {
    final String mimeType = _detectMimeType(imageBytes);
    final String base64Image = base64Encode(imageBytes);
    final String prompt = _buildPrompt(preferences);
    final Map<String, Object?>? responseFormat = _responseFormatFor(formatMode);
    final String targetLanguage = _normalizedTargetLanguage(preferences);
    final String languageRule = prefersSimplifiedChinese(targetLanguage)
        ? '目标语言固定为中国大陆标准简体中文：无论原图是日文、英文还是繁体中文，都必须全部输出标准简体中文，严禁出现任何繁体字或日文异体汉字。'
        : '目标语言固定为$targetLanguage：必须全部使用$targetLanguage输出译文。';
    return <String, Object?>{
      'model': preferences.model.trim(),
      if (stream) 'stream': true,
      if (stream && includeStreamUsage)
        'stream_options': <String, Object?>{'include_usage': true},
      if (includeThinking)
        ...buildThinkingPayloadFields(preferences.thinkingMode),
      if (responseFormat != null) 'response_format': responseFormat,
      'messages': <Map<String, Object?>>[
        <String, Object?>{
          'role': 'system',
          'content':
              '你是专业的漫画逐字翻译助手。严格按漫画实际分镜阅读顺序（日漫从右到左、从上到下；条漫从上到下）忠实逐字翻译画面中的全部文字，不做多余解释、概括或改写。'
              '$languageRule'
              '必须严格只输出合法的 JSON 对象：{"items":[{"type":"dialogue"|"narration"|"sfx","text":"译文"}]}；'
              'type 仅限 dialogue（对白）、narration（旁白/注释）、sfx（拟声/音效）。若本页无文字，必须返回 {"items":[]}。不要输出 Markdown 代码块或任何额外说明。',
        },
        <String, Object?>{
          'role': 'user',
          'content': <Map<String, Object?>>[
            <String, Object?>{'type': 'text', 'text': prompt},
            <String, Object?>{
              'type': 'image_url',
              'image_url': <String, Object?>{
                'url': 'data:$mimeType;base64,$base64Image',
              },
            },
          ],
        },
      ],
      'temperature': 0.2,
    };
  }

  Future<_ParsedNonStreamResult> _postChatCompletion({
    required Uri endpoint,
    required String apiKey,
    required Map<String, Object?> payload,
    required bool countAsTranslation,
    String comicPathKey = '',
    String comicTitle = '',
    String chapterPathKey = '',
    String chapterTitle = '',
    int pageIndex = 0,
    String modelName = '',
    String targetLanguage = '',
    String formatModeName = '',
    int imageByteLength = 0,
    bool allowFormatDowngrade = false,
    bool allowThinkingDowngrade = false,
  }) async {
    final Stopwatch stopwatch = Stopwatch()..start();
    Future<MangaTranslationRecord?> persistPrefetchRecord(
      MangaTranslationRequestOutcome outcome, {
      String canonicalText = '',
      String errorText = '',
      MangaTranslationServerUsage? usage,
      int reasoningChars = 0,
      int outputChars = 0,
      String reasoningPreview = '',
    }) async {
      if (!countAsTranslation) return null;
      stopwatch.stop();
      return MangaTranslationCacheStore.instance.insertRecord(
        MangaTranslationRecord(
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          source: MangaTranslationRequestSource.prefetch,
          outcome: outcome,
          comicPathKey: comicPathKey,
          comicTitle: comicTitle,
          chapterPathKey: chapterPathKey,
          chapterTitle: chapterTitle,
          pageIndex: pageIndex,
          endpointHost: endpoint.host,
          model: modelName,
          targetLanguage: targetLanguage,
          formatMode: formatModeName,
          imageBytes: imageByteLength,
          elapsedMs: stopwatch.elapsedMilliseconds,
          hasServerUsage: usage != null,
          promptTokens: usage?.promptTokens ?? 0,
          cachedPromptTokens: usage?.cachedPromptTokens ?? 0,
          completionTokens: usage?.completionTokens ?? 0,
          reasoningTokens: usage?.reasoningTokens ?? 0,
          reasoningChars: reasoningChars,
          outputChars: outputChars,
          translatedText: canonicalText,
          reasoningPreview: MangaTranslationCacheStore.clipPreview(
            reasoningPreview,
          ),
          errorDetail: MangaTranslationCacheStore.clipPreview(errorText),
        ),
      );
    }

    if (countAsTranslation) {
      sessionRequestCount.value += 1;
    }
    http.Response response;
    try {
      response = await http
          .post(
            endpoint,
            headers: <String, String>{
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $apiKey',
            },
            body: jsonEncode(payload),
          )
          .timeout(_requestTimeout);
    } on TimeoutException {
      unawaited(
        persistPrefetchRecord(
          MangaTranslationRequestOutcome.timeout,
          errorText: '预翻译请求超时',
        ),
      );
      throw const MangaTranslationException('请求超时，请检查网络或模型响应速度');
    } on SocketException catch (error) {
      unawaited(
        persistPrefetchRecord(
          MangaTranslationRequestOutcome.error,
          errorText: '网络连接失败：${error.message}',
        ),
      );
      throw MangaTranslationException('网络连接失败：${error.message}');
    } catch (error) {
      unawaited(
        persistPrefetchRecord(
          MangaTranslationRequestOutcome.error,
          errorText: '请求失败：$error',
        ),
      );
      throw MangaTranslationException('请求失败：$error');
    }

    final String responseBody = utf8.decode(
      response.bodyBytes,
      allowMalformed: true,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final String detail = _extractErrorMessage(responseBody);
      if (allowThinkingDowngrade &&
          _isThinkingOptionsUnsupported(
            response.statusCode,
            responseBody,
            detail,
          )) {
        if (countAsTranslation && sessionRequestCount.value > 0) {
          sessionRequestCount.value -= 1;
        }
        unawaited(
          persistPrefetchRecord(
            MangaTranslationRequestOutcome.downgradeProbe,
            errorText: 'HTTP ${response.statusCode} thinking 参数降级：$detail',
          ),
        );
        throw _ThinkingOptionsUnsupportedException(response.statusCode, detail);
      }
      if (allowFormatDowngrade &&
          _isResponseFormatUnsupported(
            response.statusCode,
            responseBody,
            detail,
          )) {
        if (countAsTranslation && sessionRequestCount.value > 0) {
          sessionRequestCount.value -= 1;
        }
        unawaited(
          persistPrefetchRecord(
            MangaTranslationRequestOutcome.downgradeProbe,
            errorText: 'HTTP ${response.statusCode} $formatModeName 降级：$detail',
          ),
        );
        throw _ResponseFormatUnsupportedException(response.statusCode, detail);
      }
      final String errMsg = detail.isEmpty
          ? '接口返回错误（HTTP ${response.statusCode}）'
          : '接口错误（HTTP ${response.statusCode}）：$detail';
      unawaited(
        persistPrefetchRecord(
          MangaTranslationRequestOutcome.error,
          errorText: errMsg,
        ),
      );
      throw MangaTranslationException(errMsg);
    }

    try {
      final _ParsedNonStreamResult parsed = _parseNonStreamResponse(
        responseBody,
      );
      if (!countAsTranslation) {
        return parsed;
      }
      final String canonical = _canonicalizeOutput(
        parsed.content,
        targetLanguage: targetLanguage,
      );
      final MangaTranslationRecord? saved = await persistPrefetchRecord(
        MangaTranslationRequestOutcome.success,
        canonicalText: canonical,
        usage: parsed.usage,
        reasoningChars: parsed.reasoningChars,
        outputChars: parsed.content.length,
        reasoningPreview: parsed.reasoningPreview,
      );
      return _ParsedNonStreamResult(
        content: canonical,
        usage: parsed.usage,
        reasoningChars: parsed.reasoningChars,
        reasoningPreview: parsed.reasoningPreview,
        savedRecord: saved,
      );
    } catch (error) {
      final _PartialBodyDiag partial = _salvageNonStreamDiag(responseBody);
      final bool isEmptyErr = error.toString().contains('空内容');
      unawaited(
        persistPrefetchRecord(
          isEmptyErr
              ? MangaTranslationRequestOutcome.empty
              : MangaTranslationRequestOutcome.error,
          errorText: error.toString(),
          usage: partial.usage,
          reasoningChars: partial.reasoningChars,
          reasoningPreview: partial.reasoningPreview,
        ),
      );
      rethrow;
    }
  }

  _PartialBodyDiag _salvageNonStreamDiag(String responseBody) {
    try {
      final Object? decoded = jsonDecode(responseBody);
      if (decoded is! Map<Object?, Object?>) {
        return const _PartialBodyDiag();
      }
      final MangaTranslationServerUsage? usage =
          MangaTranslationServerUsage.tryParse(decoded['usage']);
      String reasoning = '';
      final Object? choices = decoded['choices'];
      if (choices is List<Object?> && choices.isNotEmpty) {
        final Object? first = choices.first;
        if (first is Map<Object?, Object?>) {
          final Object? msg = first['message'];
          if (msg is Map<Object?, Object?>) {
            reasoning = _extractMessageContent(
              msg['reasoning_content'] ?? msg['reasoning'],
            );
          }
        }
      }
      return _PartialBodyDiag(
        usage: usage,
        reasoningChars: reasoning.length,
        reasoningPreview: MangaTranslationCacheStore.clipPreview(reasoning),
      );
    } catch (_) {
      return const _PartialBodyDiag();
    }
  }

  _ParsedNonStreamResult _parseNonStreamResponse(String responseBody) {
    try {
      final Object? decoded = jsonDecode(responseBody);
      if (decoded is! Map<Object?, Object?>) {
        throw const MangaTranslationException('接口返回格式异常');
      }
      final MangaTranslationServerUsage? usage =
          MangaTranslationServerUsage.tryParse(decoded['usage']);
      final Object? choices = decoded['choices'];
      if (choices is! List<Object?> || choices.isEmpty) {
        throw const MangaTranslationException('模型未返回有效翻译内容');
      }
      final Object? firstChoice = choices.first;
      if (firstChoice is! Map<Object?, Object?>) {
        throw const MangaTranslationException('模型返回结构异常');
      }
      final Object? message = firstChoice['message'];
      if (message is! Map<Object?, Object?>) {
        throw const MangaTranslationException('模型消息内容缺失');
      }
      final String reasoning = _extractMessageContent(
        message['reasoning_content'] ?? message['reasoning'],
      );
      final String text = _extractMessageContent(message['content']).trim();
      if (text.isEmpty) {
        throw const MangaTranslationException('模型返回了空内容');
      }
      return _ParsedNonStreamResult(
        content: text,
        usage: usage,
        reasoningChars: reasoning.length,
        reasoningPreview: MangaTranslationCacheStore.clipPreview(reasoning),
      );
    } on MangaTranslationException {
      rethrow;
    } catch (error) {
      throw MangaTranslationException('解析翻译结果失败：$error');
    }
  }

  _ParsedStreamChunk _parseStreamChunk(String jsonChunk) {
    try {
      final Object? decoded = jsonDecode(jsonChunk);
      if (decoded is! Map<Object?, Object?>) {
        return const _ParsedStreamChunk();
      }
      final MangaTranslationServerUsage? usage =
          MangaTranslationServerUsage.tryParse(decoded['usage']);
      final Object? choices = decoded['choices'];
      if (choices is! List<Object?> || choices.isEmpty) {
        return _ParsedStreamChunk(usage: usage);
      }
      final Object? first = choices.first;
      if (first is! Map<Object?, Object?>) {
        return _ParsedStreamChunk(usage: usage);
      }
      final Object? delta = first['delta'];
      if (delta is Map<Object?, Object?>) {
        return _ParsedStreamChunk(
          contentDelta: _extractMessageContent(delta['content']),
          reasoningDelta: _extractMessageContent(
            delta['reasoning_content'] ?? delta['reasoning'],
          ),
          usage: usage,
        );
      }
      final Object? message = first['message'];
      if (message is Map<Object?, Object?>) {
        return _ParsedStreamChunk(
          contentDelta: _extractMessageContent(message['content']),
          reasoningDelta: _extractMessageContent(
            message['reasoning_content'] ?? message['reasoning'],
          ),
          usage: usage,
        );
      }
      return _ParsedStreamChunk(usage: usage);
    } catch (_) {
      return const _ParsedStreamChunk();
    }
  }

  Future<Uint8List> _loadImageBytes(
    String imageUrl, {
    required String referer,
  }) async {
    final String trimmed = imageUrl.trim();
    if (trimmed.isEmpty) {
      throw const MangaTranslationException('当前页图片地址为空');
    }

    final Uri? uri = Uri.tryParse(trimmed);
    if (uri != null && uri.scheme == 'file') {
      final File file = File.fromUri(uri);
      if (await file.exists()) {
        return file.readAsBytes();
      }
    }

    final Uint8List? cached = await AppImageCaches.readReaderOriginalBytes(
      trimmed,
    );
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }

    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      final File directFile = File(trimmed);
      if (await directFile.exists()) {
        return directFile.readAsBytes();
      }
      throw const MangaTranslationException('当前图片格式暂不支持直接读取');
    }

    final http.Response response = await http
        .get(
          uri,
          headers: <String, String>{
            'User-Agent': AppConfig.desktopUserAgent,
            'Referer': referer.trim().isEmpty
                ? AppConfig.baseUri.toString()
                : referer.trim(),
          },
        )
        .timeout(const Duration(seconds: 25));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MangaTranslationException('下载当前页图片失败（HTTP ${response.statusCode}）');
    }
    return response.bodyBytes;
  }

  Uri _resolveChatCompletionsUri(String rawBaseUrl) {
    final String trimmed = rawBaseUrl.trim();
    if (trimmed.isEmpty) {
      throw const MangaTranslationException('Base URL 不能为空');
    }
    final String normalized = trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
    final String fullUrl = normalized.endsWith('/chat/completions')
        ? normalized
        : '$normalized/chat/completions';
    final Uri? uri = Uri.tryParse(fullUrl);
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      throw MangaTranslationException('Base URL 格式无效：$trimmed');
    }
    return uri;
  }

  static String defaultPromptFor(String targetLanguage) {
    final String target = targetLanguage.trim().isEmpty
        ? AiTranslationPreferences.defaultTargetLanguage
        : targetLanguage.trim();
    final String scriptGuard = prefersSimplifiedChinese(target)
        ? '（严格使用简体中文，不得出现繁体字）'
        : '';
    return '请严格按照漫画实际分镜阅读顺序（日漫从右到左、从上到下；条漫从上到下），'
        '将图中所有对白、旁白和拟声文字忠实逐字翻译为$target$scriptGuard，不要意译、不要增删内容，并严格按 JSON 结构输出。';
  }

  String _buildPrompt(AiTranslationPreferences preferences) {
    if (preferences.customPrompt.trim().isNotEmpty) {
      return preferences.customPrompt.trim();
    }
    return defaultPromptFor(_normalizedTargetLanguage(preferences));
  }

  String _extractMessageContent(Object? content) {
    if (content is String) {
      return content;
    }
    if (content is List<Object?>) {
      final StringBuffer buffer = StringBuffer();
      for (final Object? item in content) {
        if (item is Map<Object?, Object?>) {
          final Object? text = item['text'];
          if (text is String && text.isNotEmpty) {
            buffer.write(text);
          }
        }
      }
      return buffer.toString();
    }
    return '';
  }

  String _extractErrorMessage(String responseBody) {
    try {
      final Object? decoded = jsonDecode(responseBody);
      if (decoded is Map<Object?, Object?>) {
        final Object? error = decoded['error'];
        if (error is Map<Object?, Object?> && error['message'] is String) {
          return (error['message'] as String).trim();
        }
        if (decoded['message'] is String) {
          return (decoded['message'] as String).trim();
        }
      }
    } catch (_) {}
    final String trimmed = responseBody.trim();
    return trimmed.length > 180 ? '${trimmed.substring(0, 180)}...' : trimmed;
  }

  String _detectMimeType(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46) {
      return 'image/gif';
    }
    return 'image/jpeg';
  }

  void _putMemoryCache(String key, MangaTranslationRecord value) {
    _memoryCache.remove(key);
    _memoryCache[key] = value;
    while (_memoryCache.length > _maxMemoryCacheEntries) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
  }
}

enum _StructuredFormatMode { jsonSchema, jsonObject, none }

class _ResponseFormatUnsupportedException implements Exception {
  const _ResponseFormatUnsupportedException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() =>
      message.isEmpty ? 'HTTP $statusCode' : 'HTTP $statusCode: $message';
}

class _StreamOptionsUnsupportedException implements Exception {
  const _StreamOptionsUnsupportedException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() =>
      message.isEmpty ? 'HTTP $statusCode' : 'HTTP $statusCode: $message';
}

class _ThinkingOptionsUnsupportedException implements Exception {
  const _ThinkingOptionsUnsupportedException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() =>
      message.isEmpty ? 'HTTP $statusCode' : 'HTTP $statusCode: $message';
}

class _ParsedStreamChunk {
  const _ParsedStreamChunk({
    this.contentDelta = '',
    this.reasoningDelta = '',
    this.usage,
  });

  final String contentDelta;
  final String reasoningDelta;
  final MangaTranslationServerUsage? usage;
}

class _ParsedNonStreamResult {
  const _ParsedNonStreamResult({
    required this.content,
    this.usage,
    this.reasoningChars = 0,
    this.reasoningPreview = '',
    this.savedRecord,
  });

  final String content;
  final MangaTranslationServerUsage? usage;
  final int reasoningChars;
  final String reasoningPreview;
  final MangaTranslationRecord? savedRecord;
}

class _PartialBodyDiag {
  const _PartialBodyDiag({
    this.usage,
    this.reasoningChars = 0,
    this.reasoningPreview = '',
  });

  final MangaTranslationServerUsage? usage;
  final int reasoningChars;
  final String reasoningPreview;
}

class _PrefetchTask {
  const _PrefetchTask({
    required this.sessionToken,
    required this.memoryKey,
    required this.comicPathKey,
    required this.comicTitle,
    required this.chapterPathKey,
    required this.chapterTitle,
    required this.pageIndex,
    required this.imageUrl,
    required this.preferences,
    required this.referer,
  });

  final int sessionToken;
  final String memoryKey;
  final String comicPathKey;
  final String comicTitle;
  final String chapterPathKey;
  final String chapterTitle;
  final int pageIndex;
  final String imageUrl;
  final AiTranslationPreferences preferences;
  final String referer;
}
