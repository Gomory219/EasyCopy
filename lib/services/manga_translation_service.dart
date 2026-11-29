import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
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

class MangaTranslationService {
  MangaTranslationService._();

  static final MangaTranslationService instance = MangaTranslationService._();

  static const Duration _requestTimeout = Duration(seconds: 60);
  static const Duration _prefetchFailureCooldown = Duration(minutes: 15);
  static const int _maxMemoryCacheEntries = 200;

  /// 本次 App 运行期间实际发出的大模型翻译请求次数（命中缓存不计入）。
  final ValueNotifier<int> sessionRequestCount = ValueNotifier<int>(0);

  final LinkedHashMap<String, String> _memoryCache =
      LinkedHashMap<String, String>();
  final Map<String, Future<String>> _inFlight = <String, Future<String>>{};
  final Map<String, DateTime> _prefetchFailedUntil = <String, DateTime>{};
  final Map<String, _StructuredFormatMode> _endpointFormatModes =
      <String, _StructuredFormatMode>{};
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

  bool _isPrefetchCoolingDown(String memoryKey) {
    final DateTime? until = _prefetchFailedUntil[memoryKey];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      _prefetchFailedUntil.remove(memoryKey);
      return false;
    }
    return true;
  }

  /// 同步查询 L1 内存缓存。
  String? cachedMemoryTranslation({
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
    final String? value = _memoryCache.remove(key);
    if (value != null) {
      _memoryCache[key] = value;
    }
    return value;
  }

  /// 查询 L1 内存 + L2 SQLite 持久化缓存。
  Future<String?> readCachedTranslation({
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
  }) async {
    final String? memHit = cachedMemoryTranslation(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      imageUrl: imageUrl,
      preferences: preferences,
    );
    if (memHit != null) {
      return memHit;
    }
    final String normalizedChapter = chapterPathKey.trim();
    if (normalizedChapter.isEmpty || pageIndex < 0) {
      return null;
    }
    final String? dbHit = await MangaTranslationCacheStore.instance.read(
      chapterPathKey: normalizedChapter,
      pageIndex: pageIndex,
      targetLanguage: _normalizedTargetLanguage(preferences),
    );
    if (dbHit != null) {
      final String key = _memoryKey(
        chapterPathKey: chapterPathKey,
        pageIndex: pageIndex,
        imageUrl: imageUrl,
        preferences: preferences,
      );
      _putMemoryCache(key, dbHit);
    }
    return dbHit;
  }

  Future<void> clearAllCache() async {
    cancelPrefetch();
    _memoryCache.clear();
    _prefetchFailedUntil.clear();
    await MangaTranslationCacheStore.instance.clearAll();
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
      chapterPathKey: chapterPathKey,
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
      chapterPathKey: chapterPathKey,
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
    required String chapterPathKey,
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
          chapterPathKey: chapterPathKey,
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
      if (task.sessionToken != _prefetchSessionToken) return;
      final String? cached = await readCachedTranslation(
        chapterPathKey: task.chapterPathKey,
        pageIndex: task.pageIndex,
        imageUrl: task.imageUrl,
        preferences: task.preferences,
      );
      if (cached != null ||
          task.sessionToken != _prefetchSessionToken ||
          _inFlight.containsKey(task.memoryKey) ||
          _isPrefetchCoolingDown(task.memoryKey)) {
        return;
      }
      await translatePage(
        comicPathKey: task.comicPathKey,
        chapterPathKey: task.chapterPathKey,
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

  /// 流式翻译当前页。
  ///
  /// 请求发出后会纳入 `_inFlight` 防重；即使用户滑走取消 UI 订阅，
  /// 后台仍会把已扣费的流收完并写入缓存，避免滑回时重复请求。
  Stream<String> translatePageStream({
    required String comicPathKey,
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
    String referer = '',
    bool forceRefresh = false,
  }) {
    final StreamController<String> uiController = StreamController<String>();

    unawaited(() async {
      try {
        if (!preferences.isConfigured) {
          throw const MangaTranslationException(
            '请先配置大模型 Base URL、API Key 和模型名称',
          );
        }
        final String key = _memoryKey(
          chapterPathKey: chapterPathKey,
          pageIndex: pageIndex,
          imageUrl: imageUrl,
          preferences: preferences,
        );
        if (forceRefresh) {
          _prefetchFailedUntil.remove(key);
        } else {
          final String? cached = await readCachedTranslation(
            chapterPathKey: chapterPathKey,
            pageIndex: pageIndex,
            imageUrl: imageUrl,
            preferences: preferences,
          );
          if (cached != null) {
            if (!uiController.isClosed) {
              uiController.add(cached);
              await uiController.close();
            }
            return;
          }
          final Future<String>? existing = _inFlight[key];
          if (existing != null) {
            final String result = await existing;
            if (!uiController.isClosed) {
              uiController.add(result);
              await uiController.close();
            }
            return;
          }
        }

        final Completer<String> inFlightCompleter = Completer<String>();
        _inFlight[key] = inFlightCompleter.future;

        try {
          final String finalResult = await _executeStreamingRequest(
            imageUrl: imageUrl,
            preferences: preferences,
            referer: referer,
            onPartialText: (String partial) {
              if (!uiController.isClosed) {
                uiController.add(partial);
              }
            },
          );
          _prefetchFailedUntil.remove(key);
          _saveToCaches(
            memoryKey: key,
            comicPathKey: comicPathKey,
            chapterPathKey: chapterPathKey,
            pageIndex: pageIndex,
            preferences: preferences,
            translatedText: finalResult,
          );
          if (!inFlightCompleter.isCompleted) {
            inFlightCompleter.complete(finalResult);
          }
          if (!uiController.isClosed) {
            await uiController.close();
          }
        } catch (error, stackTrace) {
          if (!inFlightCompleter.isCompleted) {
            inFlightCompleter.completeError(error, stackTrace);
            unawaited(
              inFlightCompleter.future.then<void>((_) {}, onError: (_) {}),
            );
          }
          if (!uiController.isClosed) {
            uiController.addError(error, stackTrace);
            await uiController.close();
          }
        } finally {
          if (identical(_inFlight[key], inFlightCompleter.future)) {
            unawaited(_inFlight.remove(key));
          }
        }
      } catch (error, stackTrace) {
        if (!uiController.isClosed) {
          uiController.addError(error, stackTrace);
          await uiController.close();
        }
      }
    }());

    return uiController.stream;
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

  String _canonicalizeOutput(String raw) {
    final MangaTranslationDocument doc = MangaTranslationDocument.parseFinal(
      raw,
    );
    if (doc.isStructured) {
      return doc.toCanonicalJson();
    }
    return raw.trim();
  }

  Future<String> _executeStreamingRequest({
    required String imageUrl,
    required AiTranslationPreferences preferences,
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
    _StructuredFormatMode mode =
        _endpointFormatModes[formatKey] ?? _StructuredFormatMode.jsonSchema;

    while (true) {
      try {
        final String rawResult = await _sendStreamingHttp(
          endpoint: endpoint,
          apiKey: apiKey,
          payload: _buildImagePayload(
            imageBytes: imageBytes,
            preferences: preferences,
            stream: true,
            formatMode: mode,
          ),
          allowFormatDowngrade: mode != _StructuredFormatMode.none,
          onPartialText: onPartialText,
        );
        _endpointFormatModes[formatKey] = mode;
        final String canonical = _canonicalizeOutput(rawResult);
        onPartialText(canonical);
        return canonical;
      } on _ResponseFormatUnsupportedException {
        if (mode == _StructuredFormatMode.none) {
          rethrow;
        }
        mode = _nextDowngradedMode(mode);
        _endpointFormatModes[formatKey] = mode;
      }
    }
  }

  Future<String> _sendStreamingHttp({
    required Uri endpoint,
    required String apiKey,
    required Map<String, Object?> payload,
    required bool allowFormatDowngrade,
    required void Function(String partial) onPartialText,
  }) async {
    final http.Client client = http.Client();
    final StringBuffer accumulated = StringBuffer();
    final StringBuffer rawFallback = StringBuffer();
    bool sawSseEvent = false;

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
        throw const MangaTranslationException('请求超时，请检查网络或模型响应速度');
      } on SocketException catch (error) {
        throw MangaTranslationException('网络连接失败：${error.message}');
      } catch (error) {
        throw MangaTranslationException('请求失败：$error');
      }

      if (streamedResponse.statusCode < 200 ||
          streamedResponse.statusCode >= 300) {
        final String errorBody = await streamedResponse.stream.bytesToString();
        final String detail = _extractErrorMessage(errorBody);
        if (allowFormatDowngrade &&
            _isResponseFormatUnsupported(
              streamedResponse.statusCode,
              errorBody,
              detail,
            )) {
          if (sessionRequestCount.value > 0) {
            sessionRequestCount.value -= 1;
          }
          throw _ResponseFormatUnsupportedException(
            streamedResponse.statusCode,
            detail,
          );
        }
        throw MangaTranslationException(
          detail.isEmpty
              ? '接口返回错误（HTTP ${streamedResponse.statusCode}）'
              : '接口错误（HTTP ${streamedResponse.statusCode}）：$detail',
        );
      }

      final Stream<String> lines = streamedResponse.stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());

      await for (final String line in lines) {
        final String trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        if (trimmed.startsWith('data:')) {
          sawSseEvent = true;
          final String data = trimmed.substring(5).trim();
          if (data == '[DONE]') {
            break;
          }
          final String delta = _extractStreamDelta(data);
          if (delta.isNotEmpty) {
            accumulated.write(delta);
            onPartialText(accumulated.toString());
          }
        } else if (!sawSseEvent) {
          rawFallback.writeln(line);
        }
      }

      if (!sawSseEvent && rawFallback.isNotEmpty) {
        final String fallbackText = _parseNonStreamResponse(
          rawFallback.toString(),
        );
        accumulated.write(fallbackText);
        onPartialText(fallbackText);
      }

      final String finalResult = accumulated.toString().trim();
      if (finalResult.isEmpty) {
        throw const MangaTranslationException('模型返回了空内容');
      }
      return finalResult;
    } finally {
      client.close();
    }
  }

  Future<String> translatePage({
    required String comicPathKey,
    required String chapterPathKey,
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences preferences,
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
      final String? cached = await readCachedTranslation(
        chapterPathKey: chapterPathKey,
        pageIndex: pageIndex,
        imageUrl: imageUrl,
        preferences: preferences,
      );
      if (cached != null) {
        return cached;
      }
      final Future<String>? existing = _inFlight[key];
      if (existing != null) {
        return existing;
      }
    }

    final Future<String> task = _runTranslation(
      imageUrl: imageUrl,
      preferences: preferences,
      referer: referer,
    );
    _inFlight[key] = task;
    unawaited(
      task.then<void>((String result) {
        _prefetchFailedUntil.remove(key);
        _saveToCaches(
          memoryKey: key,
          comicPathKey: comicPathKey,
          chapterPathKey: chapterPathKey,
          pageIndex: pageIndex,
          preferences: preferences,
          translatedText: result,
        );
      }, onError: (_) {}),
    );
    unawaited(
      task.whenComplete(() {
        if (identical(_inFlight[key], task)) {
          _inFlight.remove(key);
        }
      }),
    );
    return task;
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
    return _postChatCompletion(
      endpoint: endpoint,
      apiKey: preferences.apiKey.trim(),
      payload: payload,
      countAsTranslation: false,
    );
  }

  void _saveToCaches({
    required String memoryKey,
    required String comicPathKey,
    required String chapterPathKey,
    required int pageIndex,
    required AiTranslationPreferences preferences,
    required String translatedText,
  }) {
    _putMemoryCache(memoryKey, translatedText);
    if (chapterPathKey.trim().isNotEmpty && pageIndex >= 0) {
      unawaited(
        MangaTranslationCacheStore.instance.write(
          comicPathKey: comicPathKey,
          chapterPathKey: chapterPathKey,
          pageIndex: pageIndex,
          targetLanguage: _normalizedTargetLanguage(preferences),
          model: preferences.model.trim(),
          translatedText: translatedText,
        ),
      );
    }
  }

  Future<String> _runTranslation({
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
    _StructuredFormatMode mode =
        _endpointFormatModes[formatKey] ?? _StructuredFormatMode.jsonSchema;

    while (true) {
      try {
        final String rawResult = await _postChatCompletion(
          endpoint: endpoint,
          apiKey: preferences.apiKey.trim(),
          payload: _buildImagePayload(
            imageBytes: imageBytes,
            preferences: preferences,
            stream: false,
            formatMode: mode,
          ),
          countAsTranslation: true,
          allowFormatDowngrade: mode != _StructuredFormatMode.none,
        );
        _endpointFormatModes[formatKey] = mode;
        return _canonicalizeOutput(rawResult);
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
    required _StructuredFormatMode formatMode,
  }) {
    final String mimeType = _detectMimeType(imageBytes);
    final String base64Image = base64Encode(imageBytes);
    final String prompt = _buildPrompt(preferences);
    final Map<String, Object?>? responseFormat = _responseFormatFor(formatMode);
    return <String, Object?>{
      'model': preferences.model.trim(),
      if (stream) 'stream': true,
      if (responseFormat != null) 'response_format': responseFormat,
      'messages': <Map<String, Object?>>[
        <String, Object?>{
          'role': 'system',
          'content':
              '你是专业的漫画逐字翻译助手。严格按漫画实际分镜阅读顺序（日漫从右到左、从上到下；条漫从上到下）忠实逐字翻译画面中的全部文字，不做多余解释、概括或改写。'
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

  Future<String> _postChatCompletion({
    required Uri endpoint,
    required String apiKey,
    required Map<String, Object?> payload,
    required bool countAsTranslation,
    bool allowFormatDowngrade = false,
  }) async {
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
      throw const MangaTranslationException('请求超时，请检查网络或模型响应速度');
    } on SocketException catch (error) {
      throw MangaTranslationException('网络连接失败：${error.message}');
    } catch (error) {
      throw MangaTranslationException('请求失败：$error');
    }

    final String responseBody = utf8.decode(
      response.bodyBytes,
      allowMalformed: true,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final String detail = _extractErrorMessage(responseBody);
      if (allowFormatDowngrade &&
          _isResponseFormatUnsupported(
            response.statusCode,
            responseBody,
            detail,
          )) {
        if (countAsTranslation && sessionRequestCount.value > 0) {
          sessionRequestCount.value -= 1;
        }
        throw _ResponseFormatUnsupportedException(response.statusCode, detail);
      }
      throw MangaTranslationException(
        detail.isEmpty
            ? '接口返回错误（HTTP ${response.statusCode}）'
            : '接口错误（HTTP ${response.statusCode}）：$detail',
      );
    }

    return _parseNonStreamResponse(responseBody);
  }

  String _parseNonStreamResponse(String responseBody) {
    try {
      final Object? decoded = jsonDecode(responseBody);
      if (decoded is! Map<Object?, Object?>) {
        throw const MangaTranslationException('接口返回格式异常');
      }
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
      final String text = _extractMessageContent(message['content']).trim();
      if (text.isEmpty) {
        throw const MangaTranslationException('模型返回了空内容');
      }
      return text;
    } on MangaTranslationException {
      rethrow;
    } catch (error) {
      throw MangaTranslationException('解析翻译结果失败：$error');
    }
  }

  String _extractStreamDelta(String jsonChunk) {
    try {
      final Object? decoded = jsonDecode(jsonChunk);
      if (decoded is! Map<Object?, Object?>) return '';
      final Object? choices = decoded['choices'];
      if (choices is! List<Object?> || choices.isEmpty) return '';
      final Object? first = choices.first;
      if (first is! Map<Object?, Object?>) return '';
      final Object? delta = first['delta'];
      if (delta is Map<Object?, Object?>) {
        return _extractMessageContent(delta['content']);
      }
      final Object? message = first['message'];
      if (message is Map<Object?, Object?>) {
        return _extractMessageContent(message['content']);
      }
    } catch (_) {}
    return '';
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
    return '请严格按照漫画实际分镜阅读顺序（日漫从右到左、从上到下；条漫从上到下），'
        '将图中所有对白、旁白和拟声文字忠实逐字翻译为$target，不要意译、不要增删内容，并严格按 JSON 结构输出。';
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

  void _putMemoryCache(String key, String value) {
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

class _PrefetchTask {
  const _PrefetchTask({
    required this.sessionToken,
    required this.memoryKey,
    required this.comicPathKey,
    required this.chapterPathKey,
    required this.pageIndex,
    required this.imageUrl,
    required this.preferences,
    required this.referer,
  });

  final int sessionToken;
  final String memoryKey;
  final String comicPathKey;
  final String chapterPathKey;
  final int pageIndex;
  final String imageUrl;
  final AiTranslationPreferences preferences;
  final String referer;
}
