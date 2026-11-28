import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as sqflite;

typedef TranslationCacheDirectoryProvider = Future<Directory> Function();

class MangaTranslationCacheStats {
  const MangaTranslationCacheStats({
    required this.entryCount,
    required this.sizeBytes,
  });

  final int entryCount;
  final int sizeBytes;
}

class MangaTranslationCacheStore {
  MangaTranslationCacheStore({
    TranslationCacheDirectoryProvider? directoryProvider,
    sqflite.DatabaseFactory? databaseFactory,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory,
       _databaseFactory = databaseFactory;

  static final MangaTranslationCacheStore instance =
      MangaTranslationCacheStore();

  static const String databaseName = 'manga_translation_cache.db';
  static const String _tableName = 'page_translations';
  static const int _maxStoredPages = 50000;
  static const int _pruneBatchSize = 5000;

  final TranslationCacheDirectoryProvider _directoryProvider;
  final sqflite.DatabaseFactory? _databaseFactory;

  sqflite.Database? _database;
  Future<void>? _initialization;
  Future<void> _writeQueue = Future<void>.value();
  int _writesSincePruneCheck = 0;

  Future<void> ensureInitialized() {
    return _initialization ??= _initialize();
  }

  Future<String?> read({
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
        columns: <String>['translated_text'],
        where:
            'chapter_path_key = ? AND page_index = ? AND target_language = ?',
        whereArgs: <Object?>[normalizedChapter, pageIndex, normalizedLang],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final String text =
          (rows.first['translated_text'] as String?)?.trim() ?? '';
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  Future<void> write({
    required String comicPathKey,
    required String chapterPathKey,
    required int pageIndex,
    required String targetLanguage,
    required String model,
    required String translatedText,
  }) {
    final String normalizedChapter = chapterPathKey.trim();
    final String normalizedText = translatedText.trim();
    if (normalizedChapter.isEmpty || pageIndex < 0 || normalizedText.isEmpty) {
      return Future<void>.value();
    }
    return _enqueueWrite(() async {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      await db.insert(_tableName, <String, Object?>{
        'chapter_path_key': normalizedChapter,
        'page_index': pageIndex,
        'target_language': targetLanguage.trim(),
        'comic_path_key': comicPathKey.trim(),
        'translated_text': normalizedText,
        'model': model.trim(),
        'updated_at': nowMs,
      }, conflictAlgorithm: sqflite.ConflictAlgorithm.replace);
      _writesSincePruneCheck += 1;
      if (_writesSincePruneCheck >= 50) {
        _writesSincePruneCheck = 0;
        await _pruneIfNeeded(db);
      }
    });
  }

  Future<MangaTranslationCacheStats> stats() async {
    try {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      int entryCount = 0;
      if (db != null) {
        final List<Map<String, Object?>> rows = await db.rawQuery(
          'SELECT COUNT(*) AS cnt FROM $_tableName',
        );
        if (rows.isNotEmpty) {
          final Object? rawCount = rows.first['cnt'];
          if (rawCount is int) {
            entryCount = rawCount;
          } else if (rawCount is num) {
            entryCount = rawCount.toInt();
          }
        }
      }
      int sizeBytes = 0;
      final File file = File(await _databasePath());
      if (await file.exists()) {
        sizeBytes = await file.length();
      }
      return MangaTranslationCacheStats(
        entryCount: entryCount,
        sizeBytes: sizeBytes,
      );
    } catch (_) {
      return const MangaTranslationCacheStats(entryCount: 0, sizeBytes: 0);
    }
  }

  Future<void> clearAll() {
    return _enqueueWrite(() async {
      await ensureInitialized();
      final sqflite.Database? db = _database;
      if (db == null) return;
      await db.delete(_tableName);
      try {
        await db.execute('VACUUM');
      } catch (_) {}
    });
  }

  Future<void> _pruneIfNeeded(sqflite.Database db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM $_tableName',
    );
    final int count = rows.isEmpty
        ? 0
        : ((rows.first['cnt'] as num?)?.toInt() ?? 0);
    if (count <= _maxStoredPages) {
      return;
    }
    final int toDelete = (count - _maxStoredPages) + _pruneBatchSize;
    await db.rawDelete(
      '''
      DELETE FROM $_tableName
      WHERE rowid IN (
        SELECT rowid FROM $_tableName
        ORDER BY updated_at ASC
        LIMIT ?
      )
      ''',
      <Object?>[toDelete],
    );
  }

  Future<void> _enqueueWrite(Future<void> Function() action) {
    final Future<void> next = _writeQueue.then((_) => action());
    _writeQueue = next.catchError((_) {});
    return next;
  }

  Future<void> _initialize() async {
    final String path = await _databasePath();
    final sqflite.DatabaseFactory databaseFactory =
        _databaseFactory ?? sqflite.databaseFactory;
    _database = await databaseFactory.openDatabase(
      path,
      options: sqflite.OpenDatabaseOptions(
        version: 1,
        onCreate: (sqflite.Database db, int version) async {
          await _ensureSchema(db);
        },
        onOpen: (sqflite.Database db) async {
          await _ensureSchema(db);
        },
      ),
    );
  }

  Future<void> _ensureSchema(sqflite.Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_tableName (
        chapter_path_key TEXT NOT NULL,
        page_index INTEGER NOT NULL,
        target_language TEXT NOT NULL,
        comic_path_key TEXT NOT NULL,
        translated_text TEXT NOT NULL,
        model TEXT NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (chapter_path_key, page_index, target_language)
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_${_tableName}_updated_at
      ON $_tableName (updated_at)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_${_tableName}_comic
      ON $_tableName (comic_path_key)
    ''');
  }

  Future<String> _databasePath() async {
    final Directory directory = await _directoryProvider();
    await directory.create(recursive: true);
    return '${directory.path}${Platform.pathSeparator}$databaseName';
  }
}
