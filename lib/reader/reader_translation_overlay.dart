import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:reader/models/app_preferences.dart';
import 'package:reader/models/page_models.dart';
import 'package:reader/services/app_preferences_controller.dart';
import 'package:reader/services/manga_translation_service.dart';
import 'package:reader/services/uri_keys.dart';
import 'package:reader/widgets/ai_translation_settings_page.dart';

class ReaderTranslationOverlay extends StatefulWidget {
  const ReaderTranslationOverlay({
    super.key,
    required this.page,
    required this.currentImageIndex,
    required this.preferencesController,
  });

  final ReaderPageData page;
  final int currentImageIndex;
  final AppPreferencesController preferencesController;

  @override
  State<ReaderTranslationOverlay> createState() =>
      _ReaderTranslationOverlayState();
}

class _ReaderTranslationOverlayState extends State<ReaderTranslationOverlay> {
  static const Duration _pageChangeDebounce = Duration(milliseconds: 450);

  Timer? _debounceTimer;
  StreamSubscription<String>? _streamSubscription;
  int _requestToken = 0;
  int _activePrefetchSessionToken = -1;
  String _activePrefetchChapterUri = '';
  String _followingChaptersQueuedForUri = '';
  bool _collapsed = false;
  bool _isLoading = false;
  String? _translatedText;
  String? _errorMessage;
  String _activeImageUrl = '';
  AiTranslationPreferences _lastConfig = const AiTranslationPreferences();

  @override
  void initState() {
    super.initState();
    _lastConfig = widget.preferencesController.aiTranslationPreferences;
    widget.preferencesController.addListener(_handlePreferencesChanged);
    _scheduleTranslation(immediate: true);
  }

  @override
  void didUpdateWidget(covariant ReaderTranslationOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferencesController != widget.preferencesController) {
      oldWidget.preferencesController.removeListener(_handlePreferencesChanged);
      widget.preferencesController.addListener(_handlePreferencesChanged);
    }
    if (oldWidget.page.uri != widget.page.uri) {
      _resetPrefetchState();
    }
    if (oldWidget.page.uri != widget.page.uri ||
        oldWidget.currentImageIndex != widget.currentImageIndex ||
        oldWidget.page.imageUrls.length != widget.page.imageUrls.length) {
      _scheduleTranslation(immediate: false);
    }
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    unawaited(_streamSubscription?.cancel());
    _resetPrefetchState();
    widget.preferencesController.removeListener(_handlePreferencesChanged);
    super.dispose();
  }

  void _resetPrefetchState() {
    _activePrefetchSessionToken = -1;
    _activePrefetchChapterUri = '';
    _followingChaptersQueuedForUri = '';
    MangaTranslationService.instance.cancelPrefetch();
  }

  void _handlePreferencesChanged() {
    final AiTranslationPreferences next =
        widget.preferencesController.aiTranslationPreferences;
    final bool configChanged =
        next.enabled != _lastConfig.enabled ||
        next.baseUrl != _lastConfig.baseUrl ||
        next.apiKey != _lastConfig.apiKey ||
        next.model != _lastConfig.model ||
        next.targetLanguage != _lastConfig.targetLanguage ||
        next.customPrompt != _lastConfig.customPrompt;
    final bool prefetchChanged =
        next.prefetchMode != _lastConfig.prefetchMode ||
        next.prefetchPageCount != _lastConfig.prefetchPageCount ||
        next.prefetchChapterCount != _lastConfig.prefetchChapterCount ||
        next.prefetchConcurrency != _lastConfig.prefetchConcurrency;
    _lastConfig = next;
    if (!mounted) return;
    if (!next.enabled || !next.isConfigured) {
      _debounceTimer?.cancel();
      unawaited(_streamSubscription?.cancel());
      _streamSubscription = null;
      _resetPrefetchState();
      _requestToken += 1;
      setState(() {
        _isLoading = false;
      });
      return;
    }
    if (configChanged) {
      _resetPrefetchState();
      _scheduleTranslation(immediate: true);
    } else if (prefetchChanged) {
      _resetPrefetchState();
      _prefetchNextPage();
    }
  }

  String get _comicPathKey => UriKeys.rawPathKey(widget.page.catalogHref);

  String get _chapterPathKey => UriKeys.rawPathKey(widget.page.uri);

  int _clampedPageIndex() {
    final List<String> urls = widget.page.imageUrls;
    if (urls.isEmpty) return -1;
    return widget.currentImageIndex.clamp(0, urls.length - 1);
  }

  String _currentImageUrl() {
    final int index = _clampedPageIndex();
    if (index < 0) return '';
    return widget.page.imageUrls[index].trim();
  }

  void _prefetchNextPage() {
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled ||
        !prefs.isConfigured ||
        prefs.prefetchMode == AiTranslationPrefetchMode.disabled) {
      _resetPrefetchState();
      return;
    }
    final List<String> urls = widget.page.imageUrls;
    final int currentIndex = _clampedPageIndex();
    final List<({int pageIndex, String imageUrl})> targets =
        <({int pageIndex, String imageUrl})>[];
    if (currentIndex >= 0 && currentIndex + 1 < urls.length) {
      final int startIndex = currentIndex + 1;
      final int endIndexExclusive =
          prefs.prefetchMode == AiTranslationPrefetchMode.byChapter
          ? urls.length
          : (startIndex + prefs.prefetchPageCount).clamp(
              startIndex,
              urls.length,
            );
      for (int index = startIndex; index < endIndexExclusive; index++) {
        final String url = urls[index].trim();
        if (url.isNotEmpty) {
          targets.add((pageIndex: index, imageUrl: url));
        }
      }
    }

    final int sessionToken;
    if (_activePrefetchChapterUri == widget.page.uri &&
        _activePrefetchSessionToken >= 0) {
      sessionToken = _activePrefetchSessionToken;
      MangaTranslationService.instance.appendPrefetchTargets(
        sessionToken: sessionToken,
        targets: targets,
        comicPathKey: _comicPathKey,
        chapterPathKey: _chapterPathKey,
        preferences: prefs,
        referer: widget.page.uri,
      );
    } else {
      sessionToken = MangaTranslationService.instance.startPrefetchSession(
        targets: targets,
        comicPathKey: _comicPathKey,
        chapterPathKey: _chapterPathKey,
        preferences: prefs,
        referer: widget.page.uri,
      );
      _activePrefetchSessionToken = sessionToken;
      _activePrefetchChapterUri = widget.page.uri;
    }

    if (prefs.prefetchMode == AiTranslationPrefetchMode.byChapter &&
        prefs.prefetchChapterCount > 0 &&
        widget.page.nextHref.trim().isNotEmpty &&
        _followingChaptersQueuedForUri != widget.page.uri) {
      _followingChaptersQueuedForUri = widget.page.uri;
      unawaited(
        _prefetchFollowingChapters(
          sessionToken: sessionToken,
          firstNextHref: widget.page.nextHref,
          chapterCount: prefs.prefetchChapterCount,
          preferences: prefs,
        ),
      );
    }
  }

  Future<void> _prefetchFollowingChapters({
    required int sessionToken,
    required String firstNextHref,
    required int chapterCount,
    required AiTranslationPreferences preferences,
  }) async {
    String nextHref = firstNextHref.trim();
    Uri? currentUri = Uri.tryParse(widget.page.uri);
    for (int hop = 0; hop < chapterCount && nextHref.isNotEmpty; hop++) {
      if (!mounted) return;
      final ReaderPageData? nextPage = await MangaTranslationService.instance
          .loadChapterForPrefetch(nextHref, currentUri: currentUri);
      if (!mounted || nextPage == null) return;
      final List<({int pageIndex, String imageUrl})> nextTargets =
          <({int pageIndex, String imageUrl})>[];
      for (int index = 0; index < nextPage.imageUrls.length; index++) {
        final String url = nextPage.imageUrls[index].trim();
        if (url.isNotEmpty) {
          nextTargets.add((pageIndex: index, imageUrl: url));
        }
      }
      MangaTranslationService.instance.appendPrefetchTargets(
        sessionToken: sessionToken,
        targets: nextTargets,
        comicPathKey: _comicPathKey,
        chapterPathKey: UriKeys.rawPathKey(nextPage.uri),
        preferences: preferences,
        referer: nextPage.uri,
      );
      nextHref = nextPage.nextHref.trim();
      currentUri = Uri.tryParse(nextPage.uri);
    }
  }

  void _scheduleTranslation({
    required bool immediate,
    bool forceRefresh = false,
  }) {
    _debounceTimer?.cancel();
    unawaited(_streamSubscription?.cancel());
    _streamSubscription = null;
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled || !prefs.isConfigured) {
      return;
    }
    final int pageIndex = _clampedPageIndex();
    final String imageUrl = _currentImageUrl();
    if (pageIndex < 0 || imageUrl.isEmpty) {
      setState(() {
        _activeImageUrl = '';
        _isLoading = false;
        _translatedText = null;
        _errorMessage = null;
      });
      return;
    }

    if (!forceRefresh) {
      final String? memCached = MangaTranslationService.instance
          .cachedMemoryTranslation(
            chapterPathKey: _chapterPathKey,
            pageIndex: pageIndex,
            imageUrl: imageUrl,
            preferences: prefs,
          );
      if (memCached != null) {
        _requestToken += 1;
        setState(() {
          _activeImageUrl = imageUrl;
          _isLoading = false;
          _translatedText = memCached;
          _errorMessage = null;
        });
        _prefetchNextPage();
        return;
      }

      final int lookupToken = ++_requestToken;
      setState(() {
        _activeImageUrl = imageUrl;
        _isLoading = true;
        _errorMessage = null;
        _translatedText = null;
      });
      unawaited(
        MangaTranslationService.instance
            .readCachedTranslation(
              chapterPathKey: _chapterPathKey,
              pageIndex: pageIndex,
              imageUrl: imageUrl,
              preferences: prefs,
            )
            .then((String? dbCached) {
              if (!mounted || lookupToken != _requestToken) return;
              if (dbCached != null) {
                setState(() {
                  _activeImageUrl = imageUrl;
                  _isLoading = false;
                  _translatedText = dbCached;
                  _errorMessage = null;
                });
                _prefetchNextPage();
                return;
              }
              if (immediate) {
                _startStreamingTranslation(
                  pageIndex: pageIndex,
                  imageUrl: imageUrl,
                  forceRefresh: false,
                );
              } else {
                _debounceTimer = Timer(_pageChangeDebounce, () {
                  if (!mounted || lookupToken != _requestToken) return;
                  _startStreamingTranslation(
                    pageIndex: pageIndex,
                    imageUrl: imageUrl,
                    forceRefresh: false,
                  );
                });
              }
            }),
      );
      return;
    }

    if (immediate) {
      _startStreamingTranslation(
        pageIndex: pageIndex,
        imageUrl: imageUrl,
        forceRefresh: true,
      );
      return;
    }

    setState(() {
      _activeImageUrl = imageUrl;
      _isLoading = true;
      _errorMessage = null;
      _translatedText = null;
    });
    _debounceTimer = Timer(_pageChangeDebounce, () {
      if (!mounted) return;
      _startStreamingTranslation(
        pageIndex: pageIndex,
        imageUrl: imageUrl,
        forceRefresh: true,
      );
    });
  }

  void _startStreamingTranslation({
    required int pageIndex,
    required String imageUrl,
    required bool forceRefresh,
  }) {
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled || !prefs.isConfigured || imageUrl.isEmpty) {
      return;
    }
    unawaited(_streamSubscription?.cancel());
    final int token = ++_requestToken;
    setState(() {
      _activeImageUrl = imageUrl;
      _isLoading = true;
      _errorMessage = null;
      if (forceRefresh) {
        _translatedText = null;
      }
    });

    final Stream<String> stream = MangaTranslationService.instance
        .translatePageStream(
          comicPathKey: _comicPathKey,
          chapterPathKey: _chapterPathKey,
          pageIndex: pageIndex,
          imageUrl: imageUrl,
          preferences: prefs,
          referer: widget.page.uri,
          forceRefresh: forceRefresh,
        );
    _streamSubscription = stream.listen(
      (String partialText) {
        if (!mounted || token != _requestToken) return;
        setState(() {
          _translatedText = partialText;
          _errorMessage = null;
        });
      },
      onError: (Object error) {
        if (!mounted || token != _requestToken) return;
        setState(() {
          _isLoading = false;
          _errorMessage = error.toString();
        });
      },
      onDone: () {
        if (!mounted || token != _requestToken) return;
        setState(() {
          _isLoading = false;
        });
        if (_errorMessage == null) {
          _prefetchNextPage();
        }
      },
      cancelOnError: true,
    );
  }

  void _openSettingsPage() {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (BuildContext context) {
            return AiTranslationSettingsPage(
              preferencesController: widget.preferencesController,
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled || !prefs.isConfigured) {
      return const SizedBox.shrink();
    }

    final Size screenSize = MediaQuery.sizeOf(context);
    final EdgeInsets viewPadding = MediaQuery.viewPaddingOf(context);
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final bool isWide = screenSize.width >= 760;
    final int totalPages = widget.page.imageUrls.length;
    final int pageNumber = totalPages == 0
        ? 0
        : widget.currentImageIndex.clamp(0, totalPages - 1) + 1;

    if (_collapsed) {
      return Positioned(
        top: viewPadding.top + 48,
        right: 14,
        child: _buildCollapsedPill(colorScheme, pageNumber, totalPages),
      );
    }

    final Widget card = _buildExpandedCard(
      context: context,
      colorScheme: colorScheme,
      pageNumber: pageNumber,
      totalPages: totalPages,
      isWide: isWide,
    );

    if (isWide) {
      final double maxHeight = (screenSize.height - viewPadding.top - 72).clamp(
        240.0,
        460.0,
      );
      return Positioned(
        top: viewPadding.top + 48,
        right: 16,
        width: 330,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: 220, maxHeight: maxHeight),
          child: ClipRect(
            child: AnimatedSize(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: card,
            ),
          ),
        ),
      );
    }

    final double panelHeight = (screenSize.height * 0.26).clamp(180.0, 240.0);
    return Positioned(
      left: 12,
      right: 12,
      bottom: viewPadding.bottom + 14,
      height: panelHeight,
      child: card,
    );
  }

  Widget _buildCollapsedPill(
    ColorScheme colorScheme,
    int pageNumber,
    int totalPages,
  ) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => setState(() => _collapsed = false),
        borderRadius: BorderRadius.circular(999),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: colorScheme.surface.withValues(alpha: 0.86),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: colorScheme.outlineVariant.withValues(alpha: 0.55),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (_isLoading)
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colorScheme.primary,
                      ),
                    )
                  else
                    Icon(
                      Icons.translate_rounded,
                      size: 16,
                      color: colorScheme.primary,
                    ),
                  const SizedBox(width: 6),
                  Text(
                    totalPages > 0 ? '译文 $pageNumber/$totalPages' : '译文',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildExpandedCard({
    required BuildContext context,
    required ColorScheme colorScheme,
    required int pageNumber,
    required int totalPages,
    required bool isWide,
  }) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
        child: Container(
          decoration: BoxDecoration(
            color: colorScheme.surface.withValues(alpha: 0.88),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: colorScheme.outlineVariant.withValues(alpha: 0.55),
            ),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.14),
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: isWide ? MainAxisSize.min : MainAxisSize.max,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.translate_rounded,
                      size: 17,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: 7),
                    Text(
                      '译文',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    if (totalPages > 0) ...<Widget>[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerHighest.withValues(
                            alpha: 0.72,
                          ),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '$pageNumber / $totalPages',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: colorScheme.onSurface.withValues(
                              alpha: 0.72,
                            ),
                          ),
                        ),
                      ),
                    ],
                    const Spacer(),
                    IconButton(
                      tooltip: '翻译设置',
                      visualDensity: VisualDensity.compact,
                      iconSize: 18,
                      onPressed: _openSettingsPage,
                      icon: const Icon(Icons.tune_rounded),
                    ),
                    IconButton(
                      tooltip: '收起',
                      visualDensity: VisualDensity.compact,
                      iconSize: 18,
                      onPressed: () => setState(() => _collapsed = true),
                      icon: Icon(
                        isWide
                            ? Icons.chevron_right_rounded
                            : Icons.keyboard_arrow_down_rounded,
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭翻译',
                      visualDensity: VisualDensity.compact,
                      iconSize: 18,
                      onPressed: () => unawaited(
                        widget.preferencesController
                            .updateAiTranslationPreferences(
                              (AiTranslationPreferences current) =>
                                  current.copyWith(enabled: false),
                            ),
                      ),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Divider(
                height: 1,
                color: colorScheme.outlineVariant.withValues(alpha: 0.45),
              ),
              Flexible(
                fit: isWide ? FlexFit.loose : FlexFit.tight,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                  child: _buildBody(context, colorScheme, pageNumber),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    ColorScheme colorScheme,
    int pageNumber,
  ) {
    if (_activeImageUrl.isEmpty) {
      return Text(
        '当前页面没有可翻译的漫画图片。',
        style: TextStyle(
          fontSize: 13,
          color: colorScheme.onSurface.withValues(alpha: 0.68),
        ),
      );
    }

    if (_isLoading && (_translatedText ?? '').trim().isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: colorScheme.primary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '正在识别并翻译第 $pageNumber 页漫画文字…',
                style: TextStyle(
                  fontSize: 13,
                  color: colorScheme.onSurface.withValues(alpha: 0.78),
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            _errorMessage!,
            style: TextStyle(
              fontSize: 13,
              height: 1.45,
              color: colorScheme.error,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.tonalIcon(
                onPressed: () =>
                    _scheduleTranslation(immediate: true, forceRefresh: true),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重试'),
              ),
              OutlinedButton.icon(
                onPressed: _openSettingsPage,
                icon: const Icon(Icons.tune_rounded, size: 16),
                label: const Text('检查配置'),
              ),
            ],
          ),
        ],
      );
    }

    final String text = (_translatedText ?? '').trim();
    if (text.isEmpty) {
      return Text(
        '等待翻译当前页…',
        style: TextStyle(
          fontSize: 13,
          color: colorScheme.onSurface.withValues(alpha: 0.65),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SelectableText(
          text,
          style: TextStyle(
            fontSize: 13.5,
            height: 1.65,
            color: colorScheme.onSurface,
          ),
        ),
        if (_isLoading) ...<Widget>[
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: colorScheme.primary,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '继续生成中…',
                style: TextStyle(
                  fontSize: 11.5,
                  color: colorScheme.onSurface.withValues(alpha: 0.56),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}
