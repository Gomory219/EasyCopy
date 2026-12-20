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
  late AiTranslationThinkingMode _thinkingMode;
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
  MangaTranslationStatsRange _statsRange = MangaTranslationStatsRange.all;
  MangaTranslationUsageSummary _usageSummary =
      const MangaTranslationUsageSummary();

  @override
  void initState() {
    super.initState();
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    _enabled = prefs.enabled;
    _thinkingMode = prefs.thinkingMode;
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
    MangaTranslationCacheStore.instance.revision.addListener(
      _handleStoreRevision,
    );
    unawaited(_reloadUsageSummary());
  }

  void _handleStoreRevision() {
    unawaited(_reloadUsageSummary());
    unawaited(_loadCacheStats());
  }

  Future<void> _reloadUsageSummary() async {
    final int? sinceMs = MangaTranslationCacheStore.sinceMsForRange(
      _statsRange,
    );
    final MangaTranslationUsageSummary summary =
        await MangaTranslationCacheStore.instance.querySummary(
          sinceMs: sinceMs,
        );
    if (!mounted) return;
    setState(() => _usageSummary = summary);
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
    MangaTranslationCacheStore.instance.revision.removeListener(
      _handleStoreRevision,
    );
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
      thinkingMode: _thinkingMode,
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
                    Text(
                      '思考强度',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SegmentedButton<AiTranslationThinkingMode>(
                      showSelectedIcon: false,
                      segments:
                          const <ButtonSegment<AiTranslationThinkingMode>>[
                            ButtonSegment<AiTranslationThinkingMode>(
                              value: AiTranslationThinkingMode.auto,
                              label: Text('默认'),
                            ),
                            ButtonSegment<AiTranslationThinkingMode>(
                              value: AiTranslationThinkingMode.disabled,
                              label: Text('关闭'),
                            ),
                            ButtonSegment<AiTranslationThinkingMode>(
                              value: AiTranslationThinkingMode.low,
                              label: Text('轻度'),
                            ),
                            ButtonSegment<AiTranslationThinkingMode>(
                              value: AiTranslationThinkingMode.high,
                              label: Text('高'),
                            ),
                          ],
                      selected: <AiTranslationThinkingMode>{_thinkingMode},
                      onSelectionChanged:
                          (Set<AiTranslationThinkingMode> selection) {
                            if (selection.isEmpty) return;
                            setState(() => _thinkingMode = selection.first);
                            _persistDraftNow();
                          },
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
                title: '调用与 Token 统计',
                child: Builder(
                  builder: (BuildContext context) {
                    final MangaTranslationUsageSummary stats = _usageSummary;
                    final bool hasHiddenThinking =
                        stats.reasoningTokens > 0 || stats.reasoningChars > 0;
                    final int thinkingRatio = stats.completionTokens > 0
                        ? ((stats.reasoningTokens * 100) /
                                  stats.completionTokens)
                              .round()
                        : 0;
                    final String requestSub = <String>[
                      '前台 ${stats.foregroundRequests}',
                      '预翻 ${stats.prefetchRequests}',
                      if (stats.manualRetryRequests > 0)
                        '重翻 ${stats.manualRetryRequests}',
                      if (stats.failedRequests > 0)
                        '失败 ${stats.failedRequests}',
                      if (stats.downgradeProbes > 0)
                        '探测 ${stats.downgradeProbes}',
                    ].join(' · ');
                    final String thinkingTitle = stats.reasoningTokens > 0
                        ? _formatTokenCount(stats.reasoningTokens)
                        : (stats.reasoningChars > 0
                              ? '${_formatTokenCount(stats.reasoningChars)} 字'
                              : '0');
                    final String thinkingSub = stats.reasoningTokens > 0
                        ? '占输出 $thinkingRatio% · ${stats.reasoningChars}字'
                        : (stats.reasoningChars > 0 ? '捕获隐藏思考流' : '无隐藏思考消耗');

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        SegmentedButton<MangaTranslationStatsRange>(
                          segments:
                              const <ButtonSegment<MangaTranslationStatsRange>>[
                                ButtonSegment<MangaTranslationStatsRange>(
                                  value: MangaTranslationStatsRange.all,
                                  label: Text('全部'),
                                ),
                                ButtonSegment<MangaTranslationStatsRange>(
                                  value: MangaTranslationStatsRange.today,
                                  label: Text('今日'),
                                ),
                                ButtonSegment<MangaTranslationStatsRange>(
                                  value: MangaTranslationStatsRange.last24h,
                                  label: Text('近 24 小时'),
                                ),
                              ],
                          selected: <MangaTranslationStatsRange>{_statsRange},
                          onSelectionChanged:
                              (Set<MangaTranslationStatsRange> next) {
                                if (next.isEmpty) return;
                                setState(() => _statsRange = next.first);
                                unawaited(_reloadUsageSummary());
                              },
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: _buildStatTile(
                                colorScheme: colorScheme,
                                label: '累计请求',
                                value: '${stats.totalRequests} 次',
                                subtitle: requestSub,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _buildStatTile(
                                colorScheme: colorScheme,
                                label: '输入 Token',
                                value: _formatTokenCount(stats.promptTokens),
                                subtitle:
                                    '缓存命中 ${_formatTokenCount(stats.cachedPromptTokens)}',
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: _buildStatTile(
                                colorScheme: colorScheme,
                                label: '输出总 Token',
                                value: _formatTokenCount(
                                  stats.completionTokens,
                                ),
                                subtitle:
                                    '译文 ${_formatTokenCount(stats.answerTokens)} · ${stats.outputChars}字',
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _buildStatTile(
                                colorScheme: colorScheme,
                                label: '隐藏思考消耗',
                                value: thinkingTitle,
                                subtitle: thinkingSub,
                                highlightError: hasHiddenThinking,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: FilledButton.tonalIcon(
                                onPressed: stats.logCount == 0
                                    ? null
                                    : () => _showUsageAnalyticsSheet(context),
                                icon: const Icon(
                                  Icons.analytics_outlined,
                                  size: 17,
                                ),
                                label: Text('聚合分析与流水（${stats.logCount}）'),
                              ),
                            ),
                            const SizedBox(width: 10),
                            OutlinedButton(
                              onPressed: stats.logCount == 0
                                  ? null
                                  : () =>
                                        unawaited(_confirmAndClearUsageStats()),
                              child: const Text('清零统计'),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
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
                            '$cacheText · 本次运行 $requestCount 次',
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

  static String _formatTokenCount(int value) {
    if (value < 1000) return '$value';
    if (value < 10000) {
      final String s = value.toString();
      return '${s.substring(0, 1)},${s.substring(1)}';
    }
    if (value < 1000000) {
      return '${(value / 1000).toStringAsFixed(1)}k';
    }
    return '${(value / 1000000).toStringAsFixed(2)}M';
  }

  Widget _buildStatTile({
    required ColorScheme colorScheme,
    required String label,
    required String value,
    required String subtitle,
    bool highlightError = false,
  }) {
    final Color bg = highlightError
        ? colorScheme.errorContainer.withValues(alpha: 0.5)
        : colorScheme.surfaceContainerHighest.withValues(alpha: 0.45);
    final Color valueColor = highlightError
        ? colorScheme.onErrorContainer
        : colorScheme.onSurface;
    final Color subColor = highlightError
        ? colorScheme.onErrorContainer.withValues(alpha: 0.8)
        : colorScheme.onSurfaceVariant;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: subColor,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w800,
              color: valueColor,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: subColor),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmAndClearUsageStats() async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('清零调用统计'),
          content: const Text('将清零历史调用与 Token 账单统计，不会删除本地当前生效的漫画译文缓存。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('清零'),
            ),
          ],
        );
      },
    );
    if (confirmed == true && mounted) {
      await MangaTranslationCacheStore.instance.clearUsageHistory();
      if (mounted) {
        TopNotice.show(context, '已清零调用统计');
      }
    }
  }

  void _showUsageAnalyticsSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        return FractionallySizedBox(
          heightFactor: 0.86,
          child: _UsageAnalyticsSheet(initialRange: _statsRange),
        );
      },
    );
  }
}

class _UsageAnalyticsSheet extends StatefulWidget {
  const _UsageAnalyticsSheet({required this.initialRange});

  final MangaTranslationStatsRange initialRange;

  @override
  State<_UsageAnalyticsSheet> createState() => _UsageAnalyticsSheetState();
}

class _UsageAnalyticsSheetState extends State<_UsageAnalyticsSheet> {
  late MangaTranslationStatsRange _range;
  List<MangaTranslationRecord> _records = const <MangaTranslationRecord>[];
  List<MangaTranslationComicAggregate> _byComic =
      const <MangaTranslationComicAggregate>[];
  List<MangaTranslationModelAggregate> _byModel =
      const <MangaTranslationModelAggregate>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _range = widget.initialRange;
    MangaTranslationCacheStore.instance.revision.addListener(_reloadAll);
    unawaited(_reloadAll());
  }

  @override
  void dispose() {
    MangaTranslationCacheStore.instance.revision.removeListener(_reloadAll);
    super.dispose();
  }

  Future<void> _reloadAll() async {
    final int? sinceMs = MangaTranslationCacheStore.sinceMsForRange(_range);
    final MangaTranslationCacheStore store =
        MangaTranslationCacheStore.instance;
    final (
      List<MangaTranslationRecord> records,
      List<MangaTranslationComicAggregate> byComic,
      List<MangaTranslationModelAggregate> byModel,
    ) = await (
      store.queryRecords(sinceMs: sinceMs, limit: 300),
      store.queryByComic(sinceMs: sinceMs),
      store.queryByModel(sinceMs: sinceMs),
    ).wait;
    if (!mounted) return;
    setState(() {
      _records = records;
      _byComic = byComic;
      _byModel = byModel;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return DefaultTabController(
      length: 3,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SegmentedButton<MangaTranslationStatsRange>(
              segments: const <ButtonSegment<MangaTranslationStatsRange>>[
                ButtonSegment<MangaTranslationStatsRange>(
                  value: MangaTranslationStatsRange.all,
                  label: Text('全部'),
                ),
                ButtonSegment<MangaTranslationStatsRange>(
                  value: MangaTranslationStatsRange.today,
                  label: Text('今日'),
                ),
                ButtonSegment<MangaTranslationStatsRange>(
                  value: MangaTranslationStatsRange.last24h,
                  label: Text('近 24 小时'),
                ),
              ],
              selected: <MangaTranslationStatsRange>{_range},
              onSelectionChanged: (Set<MangaTranslationStatsRange> next) {
                if (next.isEmpty) return;
                setState(() {
                  _range = next.first;
                  _loading = true;
                });
                unawaited(_reloadAll());
              },
            ),
          ),
          TabBar(
            tabs: <Widget>[
              Tab(text: '逐条流水 (${_records.length})'),
              Tab(text: '按漫画 (${_byComic.length})'),
              Tab(text: '按模型 (${_byModel.length})'),
            ],
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : TabBarView(
                    children: <Widget>[
                      _buildRecordsList(context, scheme),
                      _buildByComicList(scheme),
                      _buildByModelList(scheme),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildRecordsList(BuildContext context, ColorScheme scheme) {
    if (_records.isEmpty) {
      return Center(
        child: Text(
          '当前时间范围内暂无请求记录',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: _records.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        indent: 16,
        endIndent: 16,
        color: scheme.outlineVariant.withValues(alpha: 0.4),
      ),
      itemBuilder: (BuildContext itemContext, int index) {
        return _buildRecordTile(itemContext, scheme, _records[index]);
      },
    );
  }

  Widget _buildByComicList(ColorScheme scheme) {
    if (_byComic.isEmpty) {
      return Center(
        child: Text(
          '当前时间范围内暂无漫画统计',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: _byComic.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        indent: 16,
        endIndent: 16,
        color: scheme.outlineVariant.withValues(alpha: 0.4),
      ),
      itemBuilder: (BuildContext context, int index) {
        final MangaTranslationComicAggregate item = _byComic[index];
        final int ratio = item.completionTokens > 0
            ? ((item.reasoningTokens * 100) / item.completionTokens).round()
            : 0;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${item.totalRequests} 次',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      color: scheme.primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                '前台 ${item.foregroundRequests} · 预翻 ${item.prefetchRequests}'
                '${item.manualRetryRequests > 0 ? ' · 重翻 ${item.manualRetryRequests}' : ''}'
                '${item.failedRequests > 0 ? ' · 失败 ${item.failedRequests}' : ''}',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '输入 ${_AiTranslationSettingsPageState._formatTokenCount(item.promptTokens)} '
                '(缓存 ${_AiTranslationSettingsPageState._formatTokenCount(item.cachedPromptTokens)}) · '
                '输出 ${_AiTranslationSettingsPageState._formatTokenCount(item.completionTokens)} '
                '(思考 ${_AiTranslationSettingsPageState._formatTokenCount(item.reasoningTokens)} / 占 $ratio%)',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: item.reasoningTokens > 0
                      ? scheme.error
                      : scheme.onSurface,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildByModelList(ColorScheme scheme) {
    if (_byModel.isEmpty) {
      return Center(
        child: Text(
          '当前时间范围内暂无模型统计',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: _byModel.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        indent: 16,
        endIndent: 16,
        color: scheme.outlineVariant.withValues(alpha: 0.4),
      ),
      itemBuilder: (BuildContext context, int index) {
        final MangaTranslationModelAggregate item = _byModel[index];
        final int ratio = item.completionTokens > 0
            ? ((item.reasoningTokens * 100) / item.completionTokens).round()
            : 0;
        final String avgSec = item.avgElapsedMs >= 1000
            ? '${(item.avgElapsedMs / 1000).toStringAsFixed(1)}s'
            : '${item.avgElapsedMs}ms';
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.model.isEmpty ? '未知模型' : item.model,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${item.totalRequests} 次 · 均耗 $avgSec',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: scheme.primary,
                    ),
                  ),
                ],
              ),
              if (item.endpointHost.isNotEmpty) ...<Widget>[
                const SizedBox(height: 2),
                Text(
                  item.endpointHost,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 3),
              Text(
                '输入 ${_AiTranslationSettingsPageState._formatTokenCount(item.promptTokens)} '
                '(缓存 ${_AiTranslationSettingsPageState._formatTokenCount(item.cachedPromptTokens)}) · '
                '输出 ${_AiTranslationSettingsPageState._formatTokenCount(item.completionTokens)} '
                '(思考 ${_AiTranslationSettingsPageState._formatTokenCount(item.reasoningTokens)} / 占 $ratio%)',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: item.reasoningTokens > 0
                      ? scheme.error
                      : scheme.onSurface,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRecordTile(
    BuildContext context,
    ColorScheme scheme,
    MangaTranslationRecord item,
  ) {
    final DateTime time = DateTime.fromMillisecondsSinceEpoch(item.timestampMs);
    final String hh = time.hour.toString().padLeft(2, '0');
    final String mm = time.minute.toString().padLeft(2, '0');
    final String ss = time.second.toString().padLeft(2, '0');
    final (
      String srcLabel,
      Color badgeBg,
      Color badgeFg,
    ) = switch (item.source) {
      MangaTranslationRequestSource.foreground => (
        '前台',
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
      ),
      MangaTranslationRequestSource.prefetch => (
        '预翻',
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
      ),
      MangaTranslationRequestSource.manualRetry => (
        '重翻',
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
      ),
      MangaTranslationRequestSource.migrated => (
        '迁移',
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
      ),
    };
    final (String outcomeLabel, Color outcomeColor) = switch (item.outcome) {
      MangaTranslationRequestOutcome.success => ('成功', scheme.primary),
      MangaTranslationRequestOutcome.empty => ('空返回', scheme.error),
      MangaTranslationRequestOutcome.timeout => ('超时', scheme.error),
      MangaTranslationRequestOutcome.error => ('报错', scheme.error),
      MangaTranslationRequestOutcome.downgradeProbe => (
        '400探测',
        scheme.tertiary,
      ),
    };

    final String elapsedStr = item.elapsedMs >= 1000
        ? '${(item.elapsedMs / 1000).toStringAsFixed(1)}s'
        : '${item.elapsedMs}ms';
    final String imgKb = '${(item.imageBytes / 1024).round()}KB';
    final String titlePrefix = <String>[
      if (item.comicTitle.isNotEmpty) item.comicTitle,
      if (item.chapterTitle.isNotEmpty) item.chapterTitle,
    ].join(' · ');
    final String locationStr = titlePrefix.isNotEmpty
        ? titlePrefix
        : item.chapterPathKey;
    final String usageLine = item.hasServerUsage
        ? '输入 ${item.promptTokens} (缓存 ${item.cachedPromptTokens}) · '
              '输出 ${item.completionTokens} (思考 ${item.reasoningTokens} / 译文 ${item.answerTokens})'
        : '未返回 usage · 思考 ${item.reasoningChars}字 · 译文 ${item.outputChars}字';

    return InkWell(
      onTap: () => _showRecordDetailDialog(context, item),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: badgeBg.withValues(alpha: 0.8),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    srcLabel,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: badgeFg,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '第 ${item.pageNumber} 页',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: scheme.onSurface,
                  ),
                ),
                if (item.id != null && item.id! > 0) ...<Widget>[
                  const SizedBox(width: 6),
                  Text(
                    '#${item.id}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                Text(
                  outcomeLabel,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: outcomeColor,
                  ),
                ),
                const Spacer(),
                Text(
                  '$hh:$mm:$ss',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '耗时 $elapsedStr · 原图 $imgKb · ${item.model} · $locationStr',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 3),
            Text(
              usageLine,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: (item.reasoningTokens > 0 || item.reasoningChars > 0)
                    ? scheme.error
                    : scheme.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showRecordDetailDialog(
    BuildContext context,
    MangaTranslationRecord item,
  ) {
    final String sourceText = switch (item.source) {
      MangaTranslationRequestSource.foreground => '前台当前页',
      MangaTranslationRequestSource.prefetch => '后台预翻译',
      MangaTranslationRequestSource.manualRetry => '手动重新翻译',
      MangaTranslationRequestSource.migrated => '旧版迁移缓存',
    };
    final String report = <String>[
      if (item.id != null) '流水 ID：#${item.id}',
      '来源：$sourceText',
      if (item.comicTitle.isNotEmpty) '漫画：${item.comicTitle}',
      if (item.chapterTitle.isNotEmpty) '章节名：${item.chapterTitle}',
      '章节路径：${item.chapterPathKey}',
      '页码：第 ${item.pageNumber} 页',
      '接口域名：${item.endpointHost}',
      '模型：${item.model}',
      '结构模式：${item.formatMode}',
      '原图体积：${(item.imageBytes / 1024).toStringAsFixed(1)} KB',
      '请求耗时：${item.elapsedMs} ms',
      '服务端 usage：${item.hasServerUsage ? '有' : '无'}',
      '输入 Token：${item.promptTokens}（缓存命中 ${item.cachedPromptTokens}）',
      '输出总 Token：${item.completionTokens}（隐藏思考 ${item.reasoningTokens} / 正文译文 ${item.answerTokens}）',
      '捕获字符数：思考 ${item.reasoningChars} 字 / 正文 ${item.outputChars} 字',
      if (item.isEvicted) '译文状态：已清理缓存（保留账单依据）',
      if (item.reasoningPreview.isNotEmpty)
        '\n--- 隐藏思考内容预览 ---\n${item.reasoningPreview}',
      if (item.errorDetail.isNotEmpty) '\n--- 错误详情 ---\n${item.errorDetail}',
      if (item.translatedText.isNotEmpty)
        '\n--- 译文内容 ---\n${item.translatedText}',
    ].join('\n');

    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: Text('第 ${item.pageNumber} 页请求诊断'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: SelectableText(
                report,
                style: const TextStyle(fontSize: 12.5, height: 1.5),
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }
}
