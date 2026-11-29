import 'dart:async';

import 'package:flutter/material.dart';
import 'package:reader/models/app_preferences.dart';
import 'package:reader/services/app_preferences_controller.dart';
import 'package:reader/services/manga_translation_cache_store.dart';
import 'package:reader/services/manga_translation_service.dart';
import 'package:reader/widgets/settings_page_scaffold.dart';
import 'package:reader/widgets/settings_ui.dart';
import 'package:reader/widgets/top_notice.dart';

class AiTranslationSettingsPage extends StatefulWidget {
  const AiTranslationSettingsPage({
    required this.preferencesController,
    super.key,
  });

  final AppPreferencesController preferencesController;

  @override
  State<AiTranslationSettingsPage> createState() =>
      _AiTranslationSettingsPageState();
}

class _AiTranslationSettingsPageState extends State<AiTranslationSettingsPage> {
  static const List<String> _presetModels = <String>[
    'gemini-2.5-flash',
    'gpt-4o-mini',
    'qwen-vl-max',
    'Pro/Qwen/Qwen2.5-VL-72B-Instruct',
  ];
  static const List<int> _prefetchPageChoices = <int>[1, 2, 3, 5];
  static const List<int> _prefetchChapterChoices = <int>[0, 1, 2];
  static const List<int> _prefetchConcurrencyChoices = <int>[1, 2, 3, 5];

  late bool _enabled;
  late AiTranslationPrefetchMode _prefetchMode;
  late AiTranslationPrefetchMode _displayPrefetchMode;
  late int _prefetchPageCount;
  late int _prefetchChapterCount;
  late int _prefetchConcurrency;
  late final TextEditingController _baseUrlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _modelController;
  late final TextEditingController _targetLanguageController;
  late final TextEditingController _customPromptController;

  bool _obscureApiKey = true;
  bool _isTesting = false;
  bool _isClearingCache = false;
  bool _hasPendingTextSave = false;
  Timer? _autoSaveTimer;
  String? _testStatus;
  bool _testSucceeded = false;
  MangaTranslationCacheStats? _cacheStats;

  @override
  void initState() {
    super.initState();
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    _enabled = prefs.enabled;
    _prefetchMode = prefs.prefetchMode;
    _displayPrefetchMode =
        prefs.prefetchMode == AiTranslationPrefetchMode.disabled
        ? AiTranslationPrefetchMode.byPage
        : prefs.prefetchMode;
    _prefetchPageCount = prefs.prefetchPageCount;
    _prefetchChapterCount = prefs.prefetchChapterCount;
    _prefetchConcurrency = prefs.prefetchConcurrency;
    _baseUrlController = TextEditingController(text: prefs.baseUrl);
    _apiKeyController = TextEditingController(text: prefs.apiKey);
    _modelController = TextEditingController(text: prefs.model);
    _targetLanguageController = TextEditingController(
      text: prefs.targetLanguage,
    );
    _customPromptController = TextEditingController(text: prefs.customPrompt);
    _apiKeyController.addListener(_handleSensitiveFieldChanged);
    _modelController.addListener(_handleModelFieldChanged);
    _customPromptController.addListener(_handlePromptFieldChanged);
    for (final TextEditingController controller in <TextEditingController>[
      _baseUrlController,
      _apiKeyController,
      _modelController,
      _targetLanguageController,
      _customPromptController,
    ]) {
      controller.addListener(_scheduleAutoSave);
    }
    unawaited(_loadCacheStats());
  }

  void _handleSensitiveFieldChanged() {
    if (mounted) setState(() {});
  }

  void _handleModelFieldChanged() {
    if (mounted) setState(() {});
  }

  void _handlePromptFieldChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _autoSaveTimer?.cancel();
    if (_hasPendingTextSave) {
      _persistDraftNow(allowDisableWhenIncomplete: true);
    }
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _modelController.dispose();
    _targetLanguageController.dispose();
    _customPromptController.dispose();
    super.dispose();
  }

  void _scheduleAutoSave() {
    _hasPendingTextSave = true;
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 400), () {
      _persistDraftNow(allowDisableWhenIncomplete: false);
    });
  }

  void _persistDraftNow({bool allowDisableWhenIncomplete = true}) {
    _autoSaveTimer?.cancel();
    final AiTranslationPreferences draft = _buildDraft();
    if (draft.enabled && !draft.isConfigured) {
      if (!allowDisableWhenIncomplete) {
        // 编辑期间用户可能暂时清空 API Key 准备粘贴，不要在后台静默把开关关掉。
        return;
      }
      _hasPendingTextSave = false;
      final AiTranslationPreferences disabledDraft = draft.copyWith(
        enabled: false,
      );
      if (mounted && _enabled) {
        setState(() => _enabled = false);
      }
      unawaited(
        widget.preferencesController.updateAiTranslationPreferences(
          (_) => disabledDraft,
        ),
      );
      return;
    }
    _hasPendingTextSave = false;
    unawaited(
      widget.preferencesController.updateAiTranslationPreferences((_) => draft),
    );
  }

  Future<void> _loadCacheStats() async {
    final MangaTranslationCacheStats stats = await MangaTranslationCacheStore
        .instance
        .stats();
    if (!mounted) return;
    setState(() => _cacheStats = stats);
  }

  Future<void> _confirmAndClearCache() async {
    final MangaTranslationCacheStats? stats = _cacheStats;
    final int count = stats?.entryCount ?? 0;
    if (count == 0) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ColorScheme scheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: const Text('清空译文缓存'),
          content: Text(
            '将删除本地已保存的 $count 页译文（${_formatBytes(stats?.sizeBytes ?? 0)}），'
            '后续阅读对应页面需要重新请求接口。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('清空'),
            ),
          ],
        );
      },
    );
    if (confirmed == true && mounted) {
      await _clearCache();
    }
  }

  Future<void> _clearCache() async {
    setState(() => _isClearingCache = true);
    try {
      await MangaTranslationService.instance.clearAllCache();
      await _loadCacheStats();
      if (!mounted) return;
      TopNotice.show(context, '已清空本地翻译缓存');
    } finally {
      if (mounted) {
        setState(() => _isClearingCache = false);
      }
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  AiTranslationPreferences _buildDraft() {
    final String baseUrl = _baseUrlController.text.trim();
    final String model = _modelController.text.trim();
    final String targetLanguage = _targetLanguageController.text.trim();
    return widget.preferencesController.aiTranslationPreferences.copyWith(
      enabled: _enabled,
      baseUrl: baseUrl.isEmpty
          ? AiTranslationPreferences.defaultBaseUrl
          : baseUrl,
      apiKey: _apiKeyController.text.trim(),
      model: model.isEmpty ? AiTranslationPreferences.defaultModel : model,
      targetLanguage: targetLanguage.isEmpty
          ? AiTranslationPreferences.defaultTargetLanguage
          : targetLanguage,
      customPrompt: _customPromptController.text.trim(),
      prefetchMode: _prefetchMode,
      prefetchPageCount: _prefetchPageCount,
      prefetchChapterCount: _prefetchChapterCount,
      prefetchConcurrency: _prefetchConcurrency,
    );
  }

  Future<void> _testConnection() async {
    final AiTranslationPreferences draft = _buildDraft();
    setState(() {
      _isTesting = true;
      _testStatus = null;
      _testSucceeded = false;
    });
    final Stopwatch stopwatch = Stopwatch()..start();
    try {
      final String reply = await MangaTranslationService.instance
          .testConnection(draft);
      stopwatch.stop();
      if (!mounted) return;
      setState(() {
        _isTesting = false;
        _testSucceeded = true;
        _testStatus = '连接成功（${stopwatch.elapsedMilliseconds} ms）：$reply';
      });
    } catch (error) {
      stopwatch.stop();
      if (!mounted) return;
      setState(() {
        _isTesting = false;
        _testSucceeded = false;
        _testStatus = error.toString();
      });
    }
  }

  void _persistPrefetchSettings() {
    _persistDraftNow();
  }

  void _toggleEnabled(bool value) {
    final AiTranslationPreferences draft = _buildDraft().copyWith(
      enabled: value,
    );
    if (value && !draft.isConfigured) {
      TopNotice.show(
        context,
        '请先填写 Base URL、API Key 和模型后再启用',
        tone: TopNoticeTone.error,
      );
      return;
    }
    setState(() => _enabled = value);
    _persistDraftNow();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    return SettingsPageScaffold(
      title: 'AI 漫画翻译',
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: <Widget>[
              AppSurfaceCard(
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '启用 AI 漫画翻译',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Switch.adaptive(value: _enabled, onChanged: _toggleEnabled),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              AppSurfaceCard(
                title: '接口配置',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    TextField(
                      controller: _baseUrlController,
                      decoration: const InputDecoration(
                        labelText: 'Base URL',
                        hintText: 'https://api.openai.com/v1',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _apiKeyController,
                      obscureText: _obscureApiKey,
                      decoration: InputDecoration(
                        labelText: 'API Key',
                        hintText: 'sk-...',
                        errorText:
                            _enabled && _apiKeyController.text.trim().isEmpty
                            ? '已启用翻译，请填写 API Key'
                            : null,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          tooltip: _obscureApiKey ? '显示 API Key' : '隐藏 API Key',
                          icon: Icon(
                            _obscureApiKey
                                ? Icons.visibility_rounded
                                : Icons.visibility_off_rounded,
                          ),
                          onPressed: () =>
                              setState(() => _obscureApiKey = !_obscureApiKey),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _modelController,
                      decoration: const InputDecoration(
                        labelText: '模型',
                        hintText:
                            'gemini-2.5-flash / gpt-4o-mini / qwen-vl-max',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: _presetModels
                          .map(
                            (String preset) => ChoiceChip(
                              label: Text(
                                preset,
                                style: const TextStyle(fontSize: 12),
                              ),
                              visualDensity: VisualDensity.compact,
                              selected: _modelController.text.trim() == preset,
                              onSelected: (_) => setState(() {
                                _modelController.text = preset;
                                _modelController.selection =
                                    TextSelection.collapsed(
                                      offset: preset.length,
                                    );
                              }),
                            ),
                          )
                          .toList(growable: false),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _targetLanguageController,
                      decoration: const InputDecoration(
                        labelText: '目标语言',
                        hintText: '简体中文',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _customPromptController,
                      minLines: 2,
                      maxLines: 4,
                      decoration: const InputDecoration(
                        labelText: '自定义提示词（可选）',
                        hintText: '留空则使用默认逐字漫画翻译提示词',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                        ),
                        onPressed: () {
                          final bool hasCustom = _customPromptController.text
                              .trim()
                              .isNotEmpty;
                          if (hasCustom) {
                            _customPromptController.clear();
                          } else {
                            final String preset =
                                MangaTranslationService.defaultPromptFor(
                                  _targetLanguageController.text,
                                );
                            _customPromptController.text = preset;
                            _customPromptController.selection =
                                TextSelection.collapsed(offset: preset.length);
                          }
                        },
                        child: Text(
                          _customPromptController.text.trim().isNotEmpty
                              ? '恢复默认'
                              : '填入默认提示词',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                    if (_testStatus != null) ...<Widget>[
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color:
                              (_testSucceeded
                                      ? colorScheme.primaryContainer
                                      : colorScheme.errorContainer)
                                  .withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(
                              _testSucceeded
                                  ? Icons.check_circle_rounded
                                  : Icons.error_outline_rounded,
                              size: 18,
                              color: _testSucceeded
                                  ? colorScheme.primary
                                  : colorScheme.error,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: SelectableText(
                                _testStatus!,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  height: 1.45,
                                  color: _testSucceeded
                                      ? colorScheme.onPrimaryContainer
                                      : colorScheme.onErrorContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FilledButton.tonalIcon(
                      onPressed: _isTesting
                          ? null
                          : () => unawaited(_testConnection()),
                      icon: _isTesting
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.network_check_rounded),
                      label: Text(_isTesting ? '正在测试…' : '测试连通性'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              AppSurfaceCard(
                title: '预翻译',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    SegmentedButton<AiTranslationPrefetchMode>(
                      segments:
                          const <ButtonSegment<AiTranslationPrefetchMode>>[
                            ButtonSegment<AiTranslationPrefetchMode>(
                              value: AiTranslationPrefetchMode.disabled,
                              label: Text('关闭'),
                            ),
                            ButtonSegment<AiTranslationPrefetchMode>(
                              value: AiTranslationPrefetchMode.byPage,
                              label: Text('按页'),
                            ),
                            ButtonSegment<AiTranslationPrefetchMode>(
                              value: AiTranslationPrefetchMode.byChapter,
                              label: Text('按章'),
                            ),
                          ],
                      selected: <AiTranslationPrefetchMode>{_prefetchMode},
                      onSelectionChanged:
                          (Set<AiTranslationPrefetchMode> selection) {
                            if (selection.isEmpty) return;
                            final AiTranslationPrefetchMode next =
                                selection.first;
                            setState(() {
                              _prefetchMode = next;
                              if (next != AiTranslationPrefetchMode.disabled) {
                                _displayPrefetchMode = next;
                              }
                            });
                            _persistPrefetchSettings();
                          },
                    ),
                    ClipRect(
                      child: AnimatedSize(
                        duration: const Duration(milliseconds: 220),
                        curve: Curves.easeOutCubic,
                        alignment: Alignment.topCenter,
                        child:
                            _prefetchMode == AiTranslationPrefetchMode.disabled
                            ? const SizedBox.shrink()
                            : Padding(
                                padding: const EdgeInsets.only(top: 14),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: <Widget>[
                                    AnimatedSwitcher(
                                      duration: const Duration(
                                        milliseconds: 160,
                                      ),
                                      switchInCurve: Curves.easeOutCubic,
                                      switchOutCurve: Curves.easeInCubic,
                                      layoutBuilder:
                                          (
                                            Widget? currentChild,
                                            List<Widget> previousChildren,
                                          ) {
                                            return Stack(
                                              alignment: Alignment.topLeft,
                                              children: <Widget>[
                                                ...previousChildren,
                                                if (currentChild != null)
                                                  currentChild,
                                              ],
                                            );
                                          },
                                      child:
                                          _displayPrefetchMode ==
                                              AiTranslationPrefetchMode
                                                  .byChapter
                                          ? Column(
                                              key: const ValueKey<String>(
                                                'prefetch-chapter',
                                              ),
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: <Widget>[
                                                Text(
                                                  '预翻译章数',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w700,
                                                    color:
                                                        colorScheme.onSurface,
                                                  ),
                                                ),
                                                const SizedBox(height: 8),
                                                Wrap(
                                                  spacing: 8,
                                                  runSpacing: 6,
                                                  children: _prefetchChapterChoices
                                                      .map(
                                                        (
                                                          int count,
                                                        ) => ChoiceChip(
                                                          label: Text(
                                                            count == 0
                                                                ? '仅当前章'
                                                                : '+$count 章',
                                                          ),
                                                          selected:
                                                              _prefetchChapterCount ==
                                                              count,
                                                          onSelected: (_) {
                                                            setState(
                                                              () =>
                                                                  _prefetchChapterCount =
                                                                      count,
                                                            );
                                                            _persistPrefetchSettings();
                                                          },
                                                        ),
                                                      )
                                                      .toList(growable: false),
                                                ),
                                              ],
                                            )
                                          : Column(
                                              key: const ValueKey<String>(
                                                'prefetch-page',
                                              ),
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: <Widget>[
                                                Text(
                                                  '预翻译页数',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w700,
                                                    color:
                                                        colorScheme.onSurface,
                                                  ),
                                                ),
                                                const SizedBox(height: 8),
                                                Wrap(
                                                  spacing: 8,
                                                  runSpacing: 6,
                                                  children: _prefetchPageChoices
                                                      .map(
                                                        (
                                                          int count,
                                                        ) => ChoiceChip(
                                                          label: Text(
                                                            '+$count 页',
                                                          ),
                                                          selected:
                                                              _prefetchPageCount ==
                                                              count,
                                                          onSelected: (_) {
                                                            setState(
                                                              () =>
                                                                  _prefetchPageCount =
                                                                      count,
                                                            );
                                                            _persistPrefetchSettings();
                                                          },
                                                        ),
                                                      )
                                                      .toList(growable: false),
                                                ),
                                              ],
                                            ),
                                    ),
                                    const SizedBox(height: 14),
                                    Text(
                                      '并发数',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: colorScheme.onSurface,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 6,
                                      children: _prefetchConcurrencyChoices
                                          .map(
                                            (int count) => ChoiceChip(
                                              label: Text('$count'),
                                              selected:
                                                  _prefetchConcurrency == count,
                                              onSelected: (_) {
                                                setState(
                                                  () => _prefetchConcurrency =
                                                      count,
                                                );
                                                _persistPrefetchSettings();
                                              },
                                            ),
                                          )
                                          .toList(growable: false),
                                    ),
                                  ],
                                ),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              AppSurfaceCard(
                title: '译文缓存',
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: ValueListenableBuilder<int>(
                        valueListenable: MangaTranslationService
                            .instance
                            .sessionRequestCount,
                        builder: (BuildContext context, int requestCount, _) {
                          final String cacheText = _cacheStats == null
                              ? '统计中…'
                              : '${_cacheStats!.entryCount} 页 · ${_formatBytes(_cacheStats!.sizeBytes)}';
                          return Text(
                            '$cacheText · 本次已请求 $requestCount 次',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: colorScheme.onSurface,
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 12),
                    OutlinedButton.icon(
                      onPressed:
                          _isClearingCache ||
                              (_cacheStats?.entryCount ?? 0) == 0
                          ? null
                          : () => unawaited(_confirmAndClearCache()),
                      icon: _isClearingCache
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.delete_outline_rounded, size: 18),
                      label: const Text('清空缓存'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
