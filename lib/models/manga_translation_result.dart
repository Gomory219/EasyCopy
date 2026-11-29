import 'dart:convert';

import 'package:flutter/foundation.dart';

enum MangaTranslationItemType { dialogue, narration, sfx }

@immutable
class MangaTranslationItem {
  const MangaTranslationItem({required this.type, required this.text});

  final MangaTranslationItemType type;
  final String text;

  Map<String, Object?> toJson() {
    return <String, Object?>{'type': type.name, 'text': text};
  }
}

@immutable
class MangaTranslationDocument {
  const MangaTranslationDocument({
    required this.items,
    required this.isStructured,
    required this.isComplete,
  });

  final List<MangaTranslationItem> items;
  final bool isStructured;
  final bool isComplete;

  bool get isEmptyPage => isStructured && isComplete && items.isEmpty;

  String toCanonicalJson() {
    return jsonEncode(<String, Object?>{
      'items': items
          .map((MangaTranslationItem item) => item.toJson())
          .toList(growable: false),
    });
  }

  static final RegExp _numberedLinePattern = RegExp(
    r'^\s*(\d{1,3})\s*[.、．)）:：]\s*(.+)$',
  );

  static MangaTranslationItemType parseType(String? raw) {
    final String normalized = (raw ?? '').trim().toLowerCase();
    switch (normalized) {
      case 'narration':
      case 'caption':
      case 'note':
      case '旁白':
      case '注释':
        return MangaTranslationItemType.narration;
      case 'sfx':
      case 'sound':
      case 'sound_effect':
      case '拟声':
      case '拟声词':
      case '音效':
        return MangaTranslationItemType.sfx;
      default:
        return MangaTranslationItemType.dialogue;
    }
  }

  /// 解析完整输出（用于流结束或非流式返回，以及读取缓存时）。
  ///
  /// 优先按结构化 JSON 解析；若模型未遵守 JSON（或读取到旧版纯文本缓存），
  /// 自动回退到按行解析，避免丢弃已生成的译文。
  static MangaTranslationDocument parseFinal(String rawOutput) {
    final String cleaned = _stripCodeFences(rawOutput).trim();
    if (cleaned.isEmpty) {
      return const MangaTranslationDocument(
        items: <MangaTranslationItem>[],
        isStructured: false,
        isComplete: true,
      );
    }

    final MangaTranslationDocument? strictDoc = _tryDecodeFullJson(cleaned);
    if (strictDoc != null) {
      return strictDoc;
    }

    // 若返回的是被截断或不完全闭合的 JSON，仍尽量抢救已生成的条目。
    if (_looksLikeStructuredPayload(cleaned)) {
      final MangaTranslationDocument partial = _extractPartialItems(
        cleaned,
        isComplete: true,
      );
      if (partial.items.isNotEmpty) {
        return partial;
      }
    }

    return _parseLegacyPlainText(cleaned);
  }

  /// 解析流式输出中的增量文本。
  ///
  /// 当输出以 JSON（或 ```json）开头时，绝不把原始 `{`/`"` 语法暴露到 UI，
  /// 而是实时抽出已完成以及正在流式吐字的条目文本。
  static MangaTranslationDocument parseStreaming(String partialOutput) {
    final String cleaned = _stripLeadingFence(partialOutput).trimLeft();
    if (cleaned.isEmpty) {
      return const MangaTranslationDocument(
        items: <MangaTranslationItem>[],
        isStructured: true,
        isComplete: false,
      );
    }

    if (_looksLikeStructuredPayload(cleaned)) {
      final MangaTranslationDocument? full = _tryDecodeFullJson(
        _stripCodeFences(partialOutput).trim(),
      );
      if (full != null) {
        return MangaTranslationDocument(
          items: full.items,
          isStructured: true,
          isComplete: false,
        );
      }
      return _extractPartialItems(cleaned, isComplete: false);
    }

    // 极少数不支持结构化的模型直接吐纯文本时，流式照常展示。
    return _parseLegacyPlainText(cleaned, isComplete: false);
  }

  static bool _looksLikeStructuredPayload(String text) {
    if (text.startsWith('{') || text.startsWith('[')) {
      return true;
    }
    if (text.startsWith('```')) {
      return true;
    }
    return text.contains('"items"') && text.contains('{');
  }

  static String _stripLeadingFence(String raw) {
    String trimmed = raw.trimLeft();
    if (!trimmed.startsWith('```')) {
      return raw;
    }
    final int newline = trimmed.indexOf('\n');
    if (newline == -1) {
      return '';
    }
    trimmed = trimmed.substring(newline + 1);
    return trimmed;
  }

  static String _stripCodeFences(String raw) {
    String text = raw.trim();
    if (text.startsWith('```')) {
      final int firstNewline = text.indexOf('\n');
      if (firstNewline != -1) {
        text = text.substring(firstNewline + 1);
      } else {
        text = '';
      }
    }
    if (text.endsWith('```')) {
      text = text.substring(0, text.length - 3);
    }
    return text.trim();
  }

  static MangaTranslationDocument? _tryDecodeFullJson(String cleaned) {
    String candidate = cleaned;
    if (!candidate.startsWith('{') && !candidate.startsWith('[')) {
      final int firstBrace = candidate.indexOf('{');
      final int lastBrace = candidate.lastIndexOf('}');
      if (firstBrace >= 0 && lastBrace > firstBrace) {
        candidate = candidate.substring(firstBrace, lastBrace + 1);
      } else {
        return null;
      }
    }

    try {
      final Object? decoded = jsonDecode(candidate);
      return _fromDecodedJson(decoded);
    } catch (_) {
      return null;
    }
  }

  static MangaTranslationDocument? _fromDecodedJson(Object? decoded) {
    final List<Object?>? rawItems;
    if (decoded is Map<Object?, Object?>) {
      final Object? itemsField = decoded['items'];
      if (itemsField is! List<Object?>) {
        return null;
      }
      rawItems = itemsField;
    } else if (decoded is List<Object?>) {
      rawItems = decoded;
    } else {
      return null;
    }

    final List<MangaTranslationItem> items = <MangaTranslationItem>[];
    for (final Object? entry in rawItems) {
      if (entry is Map<Object?, Object?>) {
        final String text = ((entry['text'] as String?) ?? '').trim();
        if (text.isEmpty) continue;
        items.add(
          MangaTranslationItem(
            type: parseType(entry['type'] as String?),
            text: text,
          ),
        );
      } else if (entry is String) {
        final String text = entry.trim();
        if (text.isEmpty) continue;
        items.add(
          MangaTranslationItem(
            type: MangaTranslationItemType.dialogue,
            text: text,
          ),
        );
      }
    }
    return MangaTranslationDocument(
      items: items,
      isStructured: true,
      isComplete: true,
    );
  }

  /// 增量扫描 `{"items":[ {...}, {...` 中的已完成与正在生成的条目。
  static MangaTranslationDocument _extractPartialItems(
    String source, {
    required bool isComplete,
  }) {
    final int itemsArrayStart = _findItemsArrayStart(source);
    if (itemsArrayStart < 0) {
      return MangaTranslationDocument(
        items: const <MangaTranslationItem>[],
        isStructured: true,
        isComplete: isComplete,
      );
    }

    final List<MangaTranslationItem> items = <MangaTranslationItem>[];
    int i = itemsArrayStart + 1;
    final int len = source.length;

    while (i < len) {
      i = _skipWhitespaceAndCommas(source, i);
      if (i >= len || source[i] == ']') {
        break;
      }
      if (source[i] == '{') {
        final _ParsedPartialObject obj = _parsePartialObject(source, i);
        if (obj.text != null && obj.text!.trim().isNotEmpty) {
          items.add(
            MangaTranslationItem(
              type: parseType(obj.type),
              text: obj.text!.trimRight(),
            ),
          );
        }
        if (obj.nextIndex <= i) break;
        i = obj.nextIndex;
      } else if (source[i] == '"') {
        final _ParsedPartialString str = _parsePartialString(source, i);
        if (str.value.trim().isNotEmpty) {
          items.add(
            MangaTranslationItem(
              type: MangaTranslationItemType.dialogue,
              text: str.value.trimRight(),
            ),
          );
        }
        if (str.nextIndex <= i) break;
        i = str.nextIndex;
      } else {
        i += 1;
      }
    }

    return MangaTranslationDocument(
      items: items,
      isStructured: true,
      isComplete: isComplete,
    );
  }

  static int _findItemsArrayStart(String source) {
    final String trimmed = source.trimLeft();
    if (trimmed.startsWith('[')) {
      return source.indexOf('[');
    }
    final int keyIndex = source.indexOf('"items"');
    if (keyIndex < 0) return -1;
    final int bracketIndex = source.indexOf('[', keyIndex + 7);
    return bracketIndex;
  }

  static int _skipWhitespaceAndCommas(String source, int start) {
    int i = start;
    while (i < source.length) {
      final int code = source.codeUnitAt(i);
      if (code == 0x20 ||
          code == 0x0A ||
          code == 0x0D ||
          code == 0x09 ||
          code == 0x2C) {
        i += 1;
      } else {
        break;
      }
    }
    return i;
  }

  static _ParsedPartialObject _parsePartialObject(String source, int start) {
    int i = start + 1;
    final int len = source.length;
    String? typeValue;
    String? textValue;

    while (i < len) {
      i = _skipWhitespaceAndCommas(source, i);
      if (i >= len) break;
      if (source[i] == '}') {
        return _ParsedPartialObject(
          type: typeValue,
          text: textValue,
          nextIndex: i + 1,
        );
      }
      if (source[i] != '"') {
        i += 1;
        continue;
      }
      final _ParsedPartialString key = _parsePartialString(source, i);
      i = key.nextIndex;
      if (!key.closed) break;

      i = _skipWhitespaceAndCommas(source, i);
      if (i >= len || source[i] != ':') break;
      i += 1;
      i = _skipWhitespaceAndCommas(source, i);
      if (i >= len) break;

      if (source[i] == '"') {
        final _ParsedPartialString val = _parsePartialString(source, i);
        i = val.nextIndex;
        if (key.value == 'type') {
          typeValue = val.value;
        } else if (key.value == 'text') {
          textValue = val.value;
        }
        if (!val.closed) break;
      } else {
        // 跳过非字符串值直到逗号或右花括号。
        while (i < len && source[i] != ',' && source[i] != '}') {
          i += 1;
        }
      }
    }

    return _ParsedPartialObject(
      type: typeValue,
      text: textValue,
      nextIndex: len,
    );
  }

  static _ParsedPartialString _parsePartialString(String source, int start) {
    final StringBuffer buffer = StringBuffer();
    int i = start + 1;
    final int len = source.length;

    while (i < len) {
      final String ch = source[i];
      if (ch == '"') {
        return _ParsedPartialString(
          value: buffer.toString(),
          closed: true,
          nextIndex: i + 1,
        );
      }
      if (ch != r'\') {
        buffer.write(ch);
        i += 1;
        continue;
      }
      if (i + 1 >= len) {
        // 末尾出现未完成的转义符，等待下一个分片。
        return _ParsedPartialString(
          value: buffer.toString(),
          closed: false,
          nextIndex: len,
        );
      }
      final String esc = source[i + 1];
      switch (esc) {
        case '"':
        case r'\':
        case '/':
          buffer.write(esc);
          i += 2;
        case 'b':
          buffer.write('\b');
          i += 2;
        case 'f':
          buffer.write('\f');
          i += 2;
        case 'n':
          buffer.write('\n');
          i += 2;
        case 'r':
          buffer.write('\r');
          i += 2;
        case 't':
          buffer.write('\t');
          i += 2;
        case 'u':
          if (i + 6 > len) {
            return _ParsedPartialString(
              value: buffer.toString(),
              closed: false,
              nextIndex: len,
            );
          }
          final int? codeUnit = int.tryParse(
            source.substring(i + 2, i + 6),
            radix: 16,
          );
          if (codeUnit != null) {
            buffer.writeCharCode(codeUnit);
          }
          i += 6;
        default:
          buffer.write(esc);
          i += 2;
      }
    }

    return _ParsedPartialString(
      value: buffer.toString(),
      closed: false,
      nextIndex: len,
    );
  }

  static MangaTranslationDocument _parseLegacyPlainText(
    String rawText, {
    bool isComplete = true,
  }) {
    final List<MangaTranslationItem> items = <MangaTranslationItem>[];
    for (final String rawLine in rawText.split('\n')) {
      final String trimmed = rawLine.trim();
      if (trimmed.isEmpty) continue;
      final RegExpMatch? match = _numberedLinePattern.firstMatch(trimmed);
      final String content = match != null ? match.group(2)!.trim() : trimmed;
      if (content.isEmpty) continue;
      items.add(
        MangaTranslationItem(
          type: MangaTranslationItemType.dialogue,
          text: content,
        ),
      );
    }
    return MangaTranslationDocument(
      items: items,
      isStructured: false,
      isComplete: isComplete,
    );
  }
}

class _ParsedPartialObject {
  const _ParsedPartialObject({
    required this.type,
    required this.text,
    required this.nextIndex,
  });

  final String? type;
  final String? text;
  final int nextIndex;
}

class _ParsedPartialString {
  const _ParsedPartialString({
    required this.value,
    required this.closed,
    required this.nextIndex,
  });

  final String value;
  final bool closed;
  final int nextIndex;
}
