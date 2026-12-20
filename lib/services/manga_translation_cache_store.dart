import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as sqflite;

typedef TranslationCacheDirectoryProvider = Future<Directory> Function();

enum MangaTranslationRequestSource {
  foreground,
  prefetch,
  manualRetry,
  migrated,
}

enum MangaTranslationRequestOutcome {
  success,
  empty,
  timeout,
  error,
  downgradeProbe,
}

enum MangaTranslationStatsRange { all, today, last24h }

@immutable
class MangaTranslationCacheStats {
  const MangaTranslationCacheStats({
    required this.entryCount,
    required this.sizeBytes,
  });

  final int entryCount;
  final int sizeBytes;
}

@immutable
class MangaTranslationServerUsage {
  const MangaTranslationServerUsage({
    required this.promptTokens,
    required this.cachedPromptTokens,
    required this.completionTokens,
    required this.reasoningTokens,
  });

  final int promptTokens;
  final int cachedPromptTokens;
  final int completionTokens;
  final int reasoningTokens;

  int get answerTokens => math.max(0, completionTokens - reasoningTokens);

  static int _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim()) ?? 0;
    return 0;
  }

  static MangaTranslationServerUsage? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final int prompt = _asInt(raw['prompt_tokens'] ?? raw['input_tokens']);
    final int completion = _asInt(
      raw['completion_tokens'] ?? raw['output_tokens'],
    );
    final int total = _asInt(raw['total_tokens']);
    if (prompt == 0 && completion == 0 && total == 0) {
      return null;
    }

    int cached = _asInt(
      raw['prompt_cache_hit_tokens'] ?? raw['cache_read_input_tokens'],
    );
    final Object? promptDetails = raw['prompt_tokens_details'];
    if (cached == 0 && promptDetails is Map<Object?, Object?>) {
      cached = _asInt(promptDetails['cached_tokens']);
    }

    int reasoning = _asInt(raw['reasoning_tokens']);
    final Object? completionDetails =
        raw['completion_tokens_details'] ?? raw['output_tokens_details'];
    if (reasoning == 0 && completionDetails is Map<Object?, Object?>) {
      reasoning = _asInt(completionDetails['reasoning_tokens']);
    }

    final int effectivePrompt = prompt > 0
        ? prompt
        : math.max(0, total - completion);
    final int effectiveCompletion = completion > 0
        ? math.max(completion, reasoning)
        : math.max(0, total - effectivePrompt);

    return MangaTranslationServerUsage(
      promptTokens: effectivePrompt,
      cachedPromptTokens: cached.clamp(0, effectivePrompt),
      completionTokens: effectiveCompletion,
      reasoningTokens: reasoning.clamp(0, effectiveCompletion),
    );
  }
}

/// 单表统一记录：既是每一次翻译请求的完整账单/诊断流水，
/// 也是当 `outcome == success && !isEvicted` 时页面译文的唯一真相来源。
@immutable
class MangaTranslationRecord {
  const MangaTranslationRecord({
    this.id,
    required this.timestampMs,
    required this.source,
    required this.outcome,
    this.isEvicted = false,
    this.comicPathKey = '',
    this.comicTitle = '',
    required this.chapterPathKey,
    this.chapterTitle = '',
    required this.pageIndex,
    this.endpointHost = '',
    required this.model,
    required this.targetLanguage,
    required this.formatMode,
    required this.imageBytes,
    required this.elapsedMs,
    required this.hasServerUsage,
    required this.promptTokens,
    required this.cachedPromptTokens,
    required this.completionTokens,
    required this.reasoningTokens,
    required this.reasoningChars,
    required this.outputChars,
    this.translatedText = '',
    this.reasoningPreview = '',
    this.errorDetail = '',
  });

  factory MangaTranslationRecord.fromRow(Map<String, Object?> row) {
    return MangaTranslationRecord(
      id: MangaTranslationServerUsage._asInt(row['id']),
      timestampMs: MangaTranslationServerUsage._asInt(row['created_at']),
      source: _parseEnum(
        MangaTranslationRequestSource.values,
        row['source'],
        MangaTranslationRequestSource.foreground,
      ),
      outcome: _parseEnum(
        MangaTranslationRequestOutcome.values,
        row['outcome'],
        MangaTranslationRequestOutcome.success,
      ),
      isEvicted: MangaTranslationServerUsage._asInt(row['is_evicted']) != 0,
      comicPathKey: (row['comic_path_key'] as String?) ?? '',
      comicTitle: (row['comic_title'] as String?) ?? '',
      chapterPathKey: (row['chapter_path_key'] as String?) ?? '',
      chapterTitle: (row['chapter_title'] as String?) ?? '',
      pageIndex: MangaTranslationServerUsage._asInt(row['page_index']),
      endpointHost: (row['endpoint_host'] as String?) ?? '',
      model: (row['model'] as String?) ?? '',
      targetLanguage: (row['target_language'] as String?) ?? '',
      formatMode: (row['format_mode'] as String?) ?? '',
      imageBytes: MangaTranslationServerUsage._asInt(row['image_bytes']),
      elapsedMs: MangaTranslationServerUsage._asInt(row['elapsed_ms']),
      hasServerUsage:
          MangaTranslationServerUsage._asInt(row['has_server_usage']) != 0,
      promptTokens: MangaTranslationServerUsage._asInt(row['prompt_tokens']),
      cachedPromptTokens: MangaTranslationServerUsage._asInt(
        row['cached_prompt_tokens'],
      ),
      completionTokens: MangaTranslationServerUsage._asInt(
        row['completion_tokens'],
      ),
      reasoningTokens: MangaTranslationServerUsage._asInt(
        row['reasoning_tokens'],
      ),
      reasoningChars: MangaTranslationServerUsage._asInt(
        row['reasoning_chars'],
      ),
      outputChars: MangaTranslationServerUsage._asInt(row['output_chars']),
      translatedText: (row['translated_text'] as String?) ?? '',
      reasoningPreview: (row['reasoning_preview'] as String?) ?? '',
      errorDetail: (row['error_detail'] as String?) ?? '',
    );
  }

  final int? id;
  final int timestampMs;
  final MangaTranslationRequestSource source;
  final MangaTranslationRequestOutcome outcome;
  final bool isEvicted;
  final String comicPathKey;
  final String comicTitle;
  final String chapterPathKey;
  final String chapterTitle;
  final int pageIndex;
  final String endpointHost;
  final String model;
  final String targetLanguage;
  final String formatMode;
  final int imageBytes;
  final int elapsedMs;
  final bool hasServerUsage;
  final int promptTokens;
  final int cachedPromptTokens;
  final int completionTokens;
  final int reasoningTokens;
  final int reasoningChars;
  final int outputChars;
  final String translatedText;
  final String reasoningPreview;
  final String errorDetail;

  int get pageNumber => pageIndex + 1;

  int get answerTokens => math.max(0, completionTokens - reasoningTokens);

  MangaTranslationRecord copyWithId(int newId) {
    return MangaTranslationRecord(
      id: newId,
      timestampMs: timestampMs,
      source: source,
      outcome: outcome,
      isEvicted: isEvicted,
      comicPathKey: comicPathKey,
      comicTitle: comicTitle,
      chapterPathKey: chapterPathKey,
      chapterTitle: chapterTitle,
      pageIndex: pageIndex,
      endpointHost: endpointHost,
      model: model,
      targetLanguage: targetLanguage,
      formatMode: formatMode,
      imageBytes: imageBytes,
      elapsedMs: elapsedMs,
      hasServerUsage: hasServerUsage,
      promptTokens: promptTokens,
      cachedPromptTokens: cachedPromptTokens,
      completionTokens: completionTokens,
      reasoningTokens: reasoningTokens,
      reasoningChars: reasoningChars,
      outputChars: outputChars,
      translatedText: translatedText,
      reasoningPreview: reasoningPreview,
      errorDetail: errorDetail,
    );
  }

  Map<String, Object?> toInsertRow() {
    return <String, Object?>{
      'created_at': timestampMs,
      'source': source.name,
      'outcome': outcome.name,
      'is_evicted': isEvicted ? 1 : 0,
      'comic_path_key': comicPathKey.trim(),
      'comic_title': comicTitle.trim(),
      'chapter_path_key': chapterPathKey.trim(),
      'chapter_title': chapterTitle.trim(),
      'page_index': pageIndex,
      'endpoint_host': endpointHost.trim(),
      'model': model.trim(),
      'target_language': targetLanguage.trim(),
      'format_mode': formatMode.trim(),
      'image_bytes': imageBytes,
      'elapsed_ms': elapsedMs,
      'has_server_usage': hasServerUsage ? 1 : 0,
      'prompt_tokens': promptTokens,
      'cached_prompt_tokens': cachedPromptTokens,
      'completion_tokens': completionTokens,
      'reasoning_tokens': reasoningTokens,
      'reasoning_chars': reasoningChars,
      'output_chars': outputChars,
      'translated_text': translatedText.trim(),
      'reasoning_preview': reasoningPreview,
      'error_detail': errorDetail,
    };
  }

  static T _parseEnum<T extends Enum>(List<T> values, Object? raw, T fallback) {
    final String name = (raw as String?)?.trim() ?? '';
    for (final T v in values) {
      if (v.name == name) return v;
    }
    return fallback;
  }
}

@immutable
class MangaTranslationUsageSummary {
  const MangaTranslationUsageSummary({
    this.totalRequests = 0,
    this.foregroundRequests = 0,
    this.prefetchRequests = 0,
    this.manualRetryRequests = 0,
    this.failedRequests = 0,
    this.downgradeProbes = 0,
    this.logCount = 0,
    this.promptTokens = 0,
    this.cachedPromptTokens = 0,
    this.completionTokens = 0,
    this.reasoningTokens = 0,
    this.reasoningChars = 0,
    this.outputChars = 0,
  });

  factory MangaTranslationUsageSummary.fromRow(Map<String, Object?> row) {
    return MangaTranslationUsageSummary(
      totalRequests: MangaTranslationServerUsage._asInt(row['total_requests']),
      foregroundRequests: MangaTranslationServerUsage._asInt(
        row['foreground_requests'],
      ),
      prefetchRequests: MangaTranslationServerUsage._asInt(
        row['prefetch_requests'],
      ),
      manualRetryRequests: MangaTranslationServerUsage._asInt(
        row['manual_retry_requests'],
      ),
      failedRequests: MangaTranslationServerUsage._asInt(
        row['failed_requests'],
      ),
      downgradeProbes: MangaTranslationServerUsage._asInt(
        row['downgrade_probes'],
      ),
      logCount: MangaTranslationServerUsage._asInt(row['log_count']),
      promptTokens: MangaTranslationServerUsage._asInt(row['prompt_tokens']),
      cachedPromptTokens: MangaTranslationServerUsage._asInt(
        row['cached_prompt_tokens'],
      ),
      completionTokens: MangaTranslationServerUsage._asInt(
        row['completion_tokens'],
      ),
      reasoningTokens: MangaTranslationServerUsage._asInt(
        row['reasoning_tokens'],
      ),
      reasoningChars: MangaTranslationServerUsage._asInt(
        row['reasoning_chars'],
      ),
      outputChars: MangaTranslationServerUsage._asInt(row['output_chars']),
    );
  }

  final int totalRequests;
  final int foregroundRequests;
  final int prefetchRequests;
  final int manualRetryRequests;
  final int failedRequests;
  final int downgradeProbes;
  final int logCount;
  final int promptTokens;
  final int cachedPromptTokens;
  final int completionTokens;
  final int reasoningTokens;
  final int reasoningChars;
  final int outputChars;

  int get answerTokens => math.max(0, completionTokens - reasoningTokens);

  int get totalTokens => promptTokens + completionTokens;
}

@immutable
class MangaTranslationComicAggregate {
  const MangaTranslationComicAggregate({
    required this.comicPathKey,
    required this.comicTitle,
    required this.totalRequests,
    required this.foregroundRequests,
    required this.prefetchRequests,
    required this.manualRetryRequests,
    required this.failedRequests,
    required this.promptTokens,
    required this.cachedPromptTokens,
    required this.completionTokens,
    required this.reasoningTokens,
    required this.lastTimestampMs,
  });

  factory MangaTranslationComicAggregate.fromRow(Map<String, Object?> row) {
    return MangaTranslationComicAggregate(
      comicPathKey: (row['comic_path_key'] as String?) ?? '',
      comicTitle: (row['comic_title'] as String?) ?? '',
      totalRequests: MangaTranslationServerUsage._asInt(row['total_requests']),
      foregroundRequests: MangaTranslationServerUsage._asInt(
        row['foreground_requests'],
      ),
      prefetchRequests: MangaTranslationServerUsage._asInt(
        row['prefetch_requests'],
      ),
      manualRetryRequests: MangaTranslationServerUsage._asInt(
        row['manual_retry_requests'],
      ),
      failedRequests: MangaTranslationServerUsage._asInt(
        row['failed_requests'],
      ),
      promptTokens: MangaTranslationServerUsage._asInt(row['prompt_tokens']),
      cachedPromptTokens: MangaTranslationServerUsage._asInt(
        row['cached_prompt_tokens'],
      ),
      completionTokens: MangaTranslationServerUsage._asInt(
        row['completion_tokens'],
      ),
      reasoningTokens: MangaTranslationServerUsage._asInt(
        row['reasoning_tokens'],
      ),
      lastTimestampMs: MangaTranslationServerUsage._asInt(row['last_at']),
    );
  }

  final String comicPathKey;
  final String comicTitle;
  final int totalRequests;
  final int foregroundRequests;
  final int prefetchRequests;
  final int manualRetryRequests;
  final int failedRequests;
  final int promptTokens;
  final int cachedPromptTokens;
  final int completionTokens;
  final int reasoningTokens;
  final int lastTimestampMs;

  int get answerTokens => math.max(0, completionTokens - reasoningTokens);

  String get displayName {
    if (comicTitle.trim().isNotEmpty) return comicTitle.trim();
    if (comicPathKey.trim().isNotEmpty) return comicPathKey.trim();
    return '未知漫画';
  }
}

@immutable
class MangaTranslationModelAggregate {
  const MangaTranslationModelAggregate({
    required this.model,
    required this.endpointHost,
    required this.totalRequests,
    required this.failedRequests,
    required this.avgElapsedMs,
    required this.promptTokens,
    required this.cachedPromptTokens,
    required this.completionTokens,
    required this.reasoningTokens,
  });

  factory MangaTranslationModelAggregate.fromRow(Map<String, Object?> row) {
    return MangaTranslationModelAggregate(
      model: (row['model'] as String?) ?? '',
      endpointHost: (row['endpoint_host'] as String?) ?? '',
      totalRequests: MangaTranslationServerUsage._asInt(row['total_requests']),
      failedRequests: MangaTranslationServerUsage._asInt(
        row['failed_requests'],
      ),
      avgElapsedMs: MangaTranslationServerUsage._asInt(row['avg_elapsed_ms']),
      promptTokens: MangaTranslationServerUsage._asInt(row['prompt_tokens']),
      cachedPromptTokens: MangaTranslationServerUsage._asInt(
        row['cached_prompt_tokens'],
      ),
      completionTokens: MangaTranslationServerUsage._asInt(
        row['completion_tokens'],
      ),
      reasoningTokens: MangaTranslationServerUsage._asInt(
        row['reasoning_tokens'],
      ),
    );
  }

  final String model;
  final String endpointHost;
  final int totalRequests;
  final int failedRequests;
  final int avgElapsedMs;
  final int promptTokens;
  final int cachedPromptTokens;
  final int completionTokens;
  final int reasoningTokens;

  int get answerTokens => math.max(0, completionTokens - reasoningTokens);
}

/// 统一单表存储：合并页面译文缓存与逐次翻译请求账单流水。
///
/// - 读取某页缓存 = 查询该页最新一条 `outcome = 'success' AND is_evicted = 0` 的记录；
/// - 清空译文缓存 = 将旧记录标为 `is_evicted = 1` 并清空大文本字段，完整保留 Token 消费账单；
/// - 清零统计账单 = 删除非当前生效缓存的流水并将保留的当前缓存降为无账单基线，不丢已翻译文。
class MangaTranslationCacheStore {
  MangaTranslationCacheStore({
    TranslationCacheDirectoryProvider? directoryProvider,
    sqflite.DatabaseFactory? databaseFactory,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory,
       _databaseFactory = databaseFactory;

  static final MangaTranslationCacheStore instance =
      MangaTranslationCacheStore();

  static const String databaseName = 'manga_translation_cache.db';
  static const String _legacyUsageDbName = 'manga_translation_usage.db';
  static const String _legacyTableName = 'page_translations';
  static const String _tableName = 'manga_translations';
  static const int _maxStoredRows = 100000;
  static const int _pruneBatchSize = 5000;

  final TranslationCacheDirectoryProvider _directoryProvider;
  final sqflite.DatabaseFactory? _databaseFactory;

  @visibleForTesting
  TranslationCacheDirectoryProvider? debugDirectoryOverride;

  /// 每次新增记录、清理缓存或清零统计后递增，供设置页与统计面板实时刷新。
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  sqflite.Database? _database;
  String? _resolvedDatabasePath;
  Future<void>? _initialization;
  Future<void>? _writeQueue;
  int _writesSincePruneCheck = 0;

  Future<void> ensureInitialized() {
    return _initialization ??= _initialize();
  }

  static int? sinceMsForRange(
    MangaTranslationStatsRange range, {
    DateTime? now,
  }) {
    final DateTime ref = now ?? DateTime.now();
    switch (range) {
      case MangaTranslationStatsRange.all:
        return null;
      case MangaTranslationStatsRange.today:
        return DateTime(ref.year, ref.month, ref.day).millisecondsSinceEpoch;
      case MangaTranslationStatsRange.last24h:
        return ref.subtract(const Duration(hours: 24)).millisecondsSinceEpoch;
    }
  }

  static String clipPreview(String text, {int maxChars = 600}) {
    final String trimmed = text.trim();
    if (trimmed.length <= maxChars) return trimmed;
    return '${trimmed.substring(0, maxChars)}…';
  }

  /// 读取某章某页当前生效的最新一条成功翻译记录（含该次翻译的完整依据元数据）。
  Future<MangaTranslationRecord?> readLatestSuccess({
    required String chapterPathKey,
    required int pageIndex,
    required String targetLanguage,
  }) async {
    final String normalizedChapter = chapterPathKey.trim();
    final String normalizedLang = targetLanguage.trim();
    if (normalizedChapter.isEmpty || pageIndex < 0) {
      return null;
    }
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return null;
      final List<Map<String, Object?>> rows = await db.query(
        _tableName,
        where:
            "chapter_path_key = ? AND page_index = ? AND target_language = ? "
            "AND outcome = 'success' AND is_evicted = 0 AND translated_text != ''",
        whereArgs: <Object?>[normalizedChapter, pageIndex, normalizedLang],
        orderBy: 'id DESC',
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return MangaTranslationRecord.fromRow(rows.first);
    } catch (_) {
      return null;
    }
  }

  /// 兼容按字符串读取的简化接口。
  Future<String?> read({
    required String chapterPathKey,
    required int pageIndex,
    required String targetLanguage,
  }) async {
    final MangaTranslationRecord? record = await readLatestSuccess(
      chapterPathKey: chapterPathKey,
      pageIndex: pageIndex,
      targetLanguage: targetLanguage,
    );
    return record?.translatedText;
  }

  /// 写入一条真实的翻译请求记录（无论成功、空返回、超时、报错还是重翻），返回自增 `#id`。
  Future<MangaTranslationRecord> insertRecord(MangaTranslationRecord record) {
    final Completer<MangaTranslationRecord> completer =
        Completer<MangaTranslationRecord>();
    _enqueueWrite(() async {
      try {
        await ensureInitialized();
        final sqflite.Database? db = _database;
        if (db == null) {
          completer.complete(record);
          return;
        }
        final int id = await db.insert(_tableName, record.toInsertRow());
        _writesSincePruneCheck += 1;
        if (_writesSincePruneCheck >= 100) {
          _writesSincePruneCheck = 0;
          await _pruneIfNeeded(db);
        }
        revision.value += 1;
        completer.complete(record.copyWithId(id));
      } catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      }
    });
    return completer.future;
  }

  Future<MangaTranslationCacheStats> stats() async {
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      int entryCount = 0;
      if (db != null) {
        final List<Map<String, Object?>> rows = await db.rawQuery('''
          SELECT COUNT(*) AS cnt FROM (
            SELECT 1 FROM $_tableName
            WHERE outcome = 'success' AND is_evicted = 0 AND translated_text != ''
            GROUP BY chapter_path_key, page_index, target_language
          )
        ''');
        if (rows.isNotEmpty) {
          entryCount = MangaTranslationServerUsage._asInt(rows.first['cnt']);
        }
      }
      int sizeBytes = 0;
      final File file = File(await _databasePath());
      if (file.existsSync()) {
        sizeBytes = file.lengthSync();
      }
      return MangaTranslationCacheStats(
        entryCount: entryCount,
        sizeBytes: sizeBytes,
      );
    } catch (_) {
      return const MangaTranslationCacheStats(entryCount: 0, sizeBytes: 0);
    }
  }

  /// 清空所有有效译文缓存并释放文本空间，但保留真实请求的 Token 消费统计流水。
  Future<void> clearAll() {
    return _enqueueWrite(() async {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return;
      await db.rawDelete("DELETE FROM $_tableName WHERE source = 'migrated'");
      await db.rawUpdate('''
        UPDATE $_tableName
        SET is_evicted = 1,
            translated_text = '',
            reasoning_preview = ''
        WHERE is_evicted = 0
      ''');
      try {
        await db.execute('VACUUM');
      } catch (_) {}
      revision.value += 1;
    });
  }

  /// 清零调用与 Token 统计历史，但保留每页当前正在生效的最新译文缓存。
  Future<void> clearUsageHistory() {
    return _enqueueWrite(() async {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return;
      // 1. 删除失败/探测/已驱逐记录，以及被更新译文覆盖掉的旧版本成功记录。
      await db.rawDelete('''
        DELETE FROM $_tableName
        WHERE outcome != 'success'
           OR is_evicted = 1
           OR translated_text = ''
           OR id NOT IN (
             SELECT MAX(id) FROM $_tableName
             WHERE outcome = 'success' AND is_evicted = 0 AND translated_text != ''
             GROUP BY chapter_path_key, page_index, target_language
           )
      ''');
      // 2. 将保留下来的当前有效译文转为无账单的基线缓存行。
      await db.rawUpdate('''
        UPDATE $_tableName
        SET source = 'migrated',
            has_server_usage = 0,
            prompt_tokens = 0,
            cached_prompt_tokens = 0,
            completion_tokens = 0,
            reasoning_tokens = 0,
            reasoning_chars = 0,
            reasoning_preview = '',
            error_detail = ''
      ''');
      try {
        await db.execute('VACUUM');
      } catch (_) {}
      revision.value += 1;
    });
  }

  Future<MangaTranslationUsageSummary> querySummary({int? sinceMs}) async {
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return const MangaTranslationUsageSummary();
      final String timeFilter = sinceMs == null ? '' : 'AND created_at >= ?';
      final List<Object?> args = sinceMs == null
          ? const <Object?>[]
          : <Object?>[sinceMs];
      final List<Map<String, Object?>> rows = await db.rawQuery('''
        SELECT
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' THEN 1 ELSE 0 END), 0) AS total_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND source = 'foreground' THEN 1 ELSE 0 END), 0) AS foreground_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND source = 'prefetch' THEN 1 ELSE 0 END), 0) AS prefetch_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND source = 'manualRetry' THEN 1 ELSE 0 END), 0) AS manual_retry_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND outcome != 'success' THEN 1 ELSE 0 END), 0) AS failed_requests,
          COALESCE(SUM(CASE WHEN outcome = 'downgradeProbe' THEN 1 ELSE 0 END), 0) AS downgrade_probes,
          COUNT(*) AS log_count,
          COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
          COALESCE(SUM(cached_prompt_tokens), 0) AS cached_prompt_tokens,
          COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
          COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
          COALESCE(SUM(reasoning_chars), 0) AS reasoning_chars,
          COALESCE(SUM(output_chars), 0) AS output_chars
        FROM $_tableName
        WHERE source != 'migrated' $timeFilter
      ''', args);
      if (rows.isEmpty) return const MangaTranslationUsageSummary();
      return MangaTranslationUsageSummary.fromRow(rows.first);
    } catch (_) {
      return const MangaTranslationUsageSummary();
    }
  }

  Future<List<MangaTranslationComicAggregate>> queryByComic({
    int? sinceMs,
  }) async {
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return const <MangaTranslationComicAggregate>[];
      final String timeFilter = sinceMs == null ? '' : 'AND created_at >= ?';
      final List<Object?> args = sinceMs == null
          ? const <Object?>[]
          : <Object?>[sinceMs];
      final List<Map<String, Object?>> rows = await db.rawQuery('''
        SELECT
          comic_path_key,
          MAX(CASE WHEN comic_title != '' THEN comic_title ELSE NULL END) AS comic_title,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' THEN 1 ELSE 0 END), 0) AS total_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND source = 'foreground' THEN 1 ELSE 0 END), 0) AS foreground_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND source = 'prefetch' THEN 1 ELSE 0 END), 0) AS prefetch_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND source = 'manualRetry' THEN 1 ELSE 0 END), 0) AS manual_retry_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND outcome != 'success' THEN 1 ELSE 0 END), 0) AS failed_requests,
          COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
          COALESCE(SUM(cached_prompt_tokens), 0) AS cached_prompt_tokens,
          COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
          COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
          COALESCE(MAX(created_at), 0) AS last_at
        FROM $_tableName
        WHERE source != 'migrated' $timeFilter
        GROUP BY comic_path_key
        ORDER BY completion_tokens DESC, total_requests DESC
      ''', args);
      return rows
          .map(MangaTranslationComicAggregate.fromRow)
          .toList(growable: false);
    } catch (_) {
      return const <MangaTranslationComicAggregate>[];
    }
  }

  Future<List<MangaTranslationModelAggregate>> queryByModel({
    int? sinceMs,
  }) async {
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return const <MangaTranslationModelAggregate>[];
      final String timeFilter = sinceMs == null ? '' : 'AND created_at >= ?';
      final List<Object?> args = sinceMs == null
          ? const <Object?>[]
          : <Object?>[sinceMs];
      final List<Map<String, Object?>> rows = await db.rawQuery('''
        SELECT
          model,
          endpoint_host,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' THEN 1 ELSE 0 END), 0) AS total_requests,
          COALESCE(SUM(CASE WHEN outcome != 'downgradeProbe' AND outcome != 'success' THEN 1 ELSE 0 END), 0) AS failed_requests,
          COALESCE(ROUND(AVG(CASE WHEN outcome != 'downgradeProbe' THEN elapsed_ms END)), 0) AS avg_elapsed_ms,
          COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
          COALESCE(SUM(cached_prompt_tokens), 0) AS cached_prompt_tokens,
          COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
          COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens
        FROM $_tableName
        WHERE source != 'migrated' $timeFilter
        GROUP BY model, endpoint_host
        ORDER BY completion_tokens DESC, total_requests DESC
      ''', args);
      return rows
          .map(MangaTranslationModelAggregate.fromRow)
          .toList(growable: false);
    } catch (_) {
      return const <MangaTranslationModelAggregate>[];
    }
  }

  Future<List<MangaTranslationRecord>> queryRecords({
    int? sinceMs,
    int limit = 300,
    int offset = 0,
  }) async {
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return const <MangaTranslationRecord>[];
      final List<Map<String, Object?>> rows = await db.query(
        _tableName,
        where: sinceMs == null
            ? "source != 'migrated'"
            : "source != 'migrated' AND created_at >= ?",
        whereArgs: sinceMs == null ? null : <Object?>[sinceMs],
        orderBy: 'created_at DESC, id DESC',
        limit: limit,
        offset: offset,
      );
      return rows.map(MangaTranslationRecord.fromRow).toList(growable: false);
    } catch (_) {
      return const <MangaTranslationRecord>[];
    }
  }

  @visibleForTesting
  Future<void> closeForTest() async {
    final Future<void>? pending = _writeQueue;
    _writeQueue = null;
    if (pending != null) {
      await pending;
    }
    await _database?.close();
    _database = null;
    _resolvedDatabasePath = null;
    _initialization = null;
  }

  Future<void> _pruneIfNeeded(sqflite.Database db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM $_tableName',
    );
    final int count = rows.isEmpty
        ? 0
        : MangaTranslationServerUsage._asInt(rows.first['cnt']);
    if (count <= _maxStoredRows) return;
    final int toDelete = (count - _maxStoredRows) + _pruneBatchSize;
    await db.rawDelete(
      '''
      DELETE FROM $_tableName
      WHERE id IN (
        SELECT id FROM $_tableName
        ORDER BY created_at ASC, id ASC
        LIMIT ?
      )
      ''',
      <Object?>[toDelete],
    );
  }

  Future<void> _enqueueWrite(Future<void> Function() action) {
    final Future<void>? prev = _writeQueue;
    final Future<void> next = prev == null
        ? Future<void>.sync(action)
        : prev.then((_) => action());
    late final Future<void> tracked;
    tracked = next.catchError((_) {}).whenComplete(() {
      if (identical(_writeQueue, tracked)) {
        _writeQueue = null;
      }
    });
    _writeQueue = tracked;
    return next;
  }

  Future<void> _initialize() async {
    final String path = await _databasePath();
    final sqflite.DatabaseFactory databaseFactory =
        _databaseFactory ?? sqflite.databaseFactory;
    _database = await databaseFactory.openDatabase(
      path,
      options: sqflite.OpenDatabaseOptions(
        version: 2,
        onCreate: (sqflite.Database db, int version) async {
          await _ensureSchemaAndMigrate(db);
        },
        onUpgrade: (sqflite.Database db, int oldVersion, int newVersion) async {
          await _ensureSchemaAndMigrate(db);
        },
        onOpen: (sqflite.Database db) async {
          await _ensureSchemaAndMigrate(db);
        },
      ),
    );
    unawaited(_cleanupLegacyUsageDbIfPresent());
  }

  Future<void> _ensureSchemaAndMigrate(sqflite.Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_tableName (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at INTEGER NOT NULL,
        source TEXT NOT NULL,
        outcome TEXT NOT NULL,
        is_evicted INTEGER NOT NULL DEFAULT 0,
        comic_path_key TEXT NOT NULL,
        comic_title TEXT NOT NULL,
        chapter_path_key TEXT NOT NULL,
        chapter_title TEXT NOT NULL,
        page_index INTEGER NOT NULL,
        endpoint_host TEXT NOT NULL,
        model TEXT NOT NULL,
        target_language TEXT NOT NULL,
        format_mode TEXT NOT NULL,
        image_bytes INTEGER NOT NULL,
        elapsed_ms INTEGER NOT NULL,
        has_server_usage INTEGER NOT NULL,
        prompt_tokens INTEGER NOT NULL,
        cached_prompt_tokens INTEGER NOT NULL,
        completion_tokens INTEGER NOT NULL,
        reasoning_tokens INTEGER NOT NULL,
        reasoning_chars INTEGER NOT NULL,
        output_chars INTEGER NOT NULL,
        translated_text TEXT NOT NULL,
        reasoning_preview TEXT NOT NULL,
        error_detail TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_${_tableName}_lookup
      ON $_tableName (chapter_path_key, page_index, target_language, outcome, is_evicted, id DESC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_${_tableName}_created_at
      ON $_tableName (created_at DESC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_${_tableName}_comic
      ON $_tableName (comic_path_key, created_at DESC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_${_tableName}_model
      ON $_tableName (model, created_at DESC)
    ''');

    // 无损迁移旧版 v1 `page_translations` 表中的已缓存译文。
    final List<Map<String, Object?>> legacyTables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      <Object?>[_legacyTableName],
    );
    if (legacyTables.isNotEmpty) {
      await db.execute('''
        INSERT INTO $_tableName (
          created_at, source, outcome, is_evicted,
          comic_path_key, comic_title, chapter_path_key, chapter_title,
          page_index, endpoint_host, model, target_language, format_mode,
          image_bytes, elapsed_ms, has_server_usage,
          prompt_tokens, cached_prompt_tokens, completion_tokens,
          reasoning_tokens, reasoning_chars, output_chars,
          translated_text, reasoning_preview, error_detail
        )
        SELECT
          updated_at, 'migrated', 'success', 0,
          comic_path_key, '', chapter_path_key, '',
          page_index, '', model, target_language, 'legacy',
          0, 0, 0,
          0, 0, 0,
          0, 0, LENGTH(translated_text),
          translated_text, '', ''
        FROM $_legacyTableName
        WHERE TRIM(translated_text) != ''
      ''');
      await db.execute('DROP TABLE IF EXISTS $_legacyTableName');
    }
  }

  Future<Directory> _resolveDirectory() {
    final TranslationCacheDirectoryProvider? override = debugDirectoryOverride;
    if (override != null) {
      return override();
    }
    return _directoryProvider();
  }

  Future<void> _cleanupLegacyUsageDbIfPresent() async {
    try {
      final Directory directory = await _resolveDirectory();
      final File oldFile = File(
        '${directory.path}${Platform.pathSeparator}$_legacyUsageDbName',
      );
      if (oldFile.existsSync()) {
        oldFile.deleteSync();
      }
    } catch (_) {}
  }

  Future<String> _databasePath() async {
    final String? cached = _resolvedDatabasePath;
    if (cached != null) return cached;
    final Directory directory = await _resolveDirectory();
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    final String resolved =
        '${directory.path}${Platform.pathSeparator}$databaseName';
    _resolvedDatabasePath = resolved;
    return resolved;
  }
}
