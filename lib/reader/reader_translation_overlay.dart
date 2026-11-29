import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import 'package:reader/models/app_preferences.dart';
import 'package:reader/models/manga_translation_result.dart';
import 'package:reader/models/page_models.dart';
import 'package:reader/services/app_preferences_controller.dart';
import 'package:reader/services/manga_translation_service.dart';
import 'package:reader/services/uri_keys.dart';
import 'package:reader/widgets/ai_translation_settings_page.dart';

class ReaderTranslationOverlay extends StatefulWidget {
  const ReaderTranslationOverlay({
    super.key,
    required this.page,
    required this.visiblePageIndices,
    required this.preferencesController,
    this.suppressed = false,
    this.isRightToLeft = false,
  });

  final ReaderPageData page;
  final List<int> visiblePageIndices;
  final AppPreferencesController preferencesController;
  final bool suppressed;
  final bool isRightToLeft;

  @override
  State<ReaderTranslationOverlay> createState() =>
      _ReaderTranslationOverlayState();
}

class _PageTranslationState {
  const _PageTranslationState({
    this.isLoading = false,
    this.translatedText,
    this.errorMessage,
  });

  final bool isLoading;
  final String? translatedText;
  final String? errorMessage;

  _PageTranslationState copyWith({
    bool? isLoading,
    String? translatedText,
    bool clearText = false,
    String? errorMessage,
    bool clearError = false,
  }) {
    return _PageTranslationState(
      isLoading: isLoading ?? this.isLoading,
      translatedText: clearText
          ? null
          : (translatedText ?? this.translatedText),
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class _HeaderGatedScrollPhysics extends BouncingScrollPhysics {
  const _HeaderGatedScrollPhysics({
    required this.blockScrollDown,
    super.parent,
  });

  final bool blockScrollDown;

  @override
  _HeaderGatedScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return _HeaderGatedScrollPhysics(
      blockScrollDown: blockScrollDown,
      parent: buildParent(ancestor),
    );
  }

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) {
    // offset < 0 表示手指向滑（向下翻内容）：头部未隐藏前禁止正文下滚。
    if (blockScrollDown && offset < 0) {
      return 0.0;
    }
    return super.applyPhysicsToUserOffset(position, offset);
  }

  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    // value > position.pixels 表示尝试向下滚动（如鼠标滚轮）。
    if (blockScrollDown && value > position.pixels) {
      return value - position.pixels;
    }
    return super.applyBoundaryConditions(position, value);
  }
}

class _ReaderTranslationOverlayState extends State<ReaderTranslationOverlay> {
  static const Duration _pageChangeDebounce = Duration(milliseconds: 450);
  static const Duration _loadingRevealDelay = Duration(milliseconds: 90);
  static const Duration _wheelHideCooldown = Duration(milliseconds: 260);
  static const double _desktopCardWidth = 344;

  final ScrollController _bodyScrollController = ScrollController();
  final Map<int, Timer> _debounceTimers = <int, Timer>{};
  final Map<int, Timer> _loadingRevealTimers = <int, Timer>{};
  final Map<int, StreamSubscription<String>> _streamSubscriptions =
      <int, StreamSubscription<String>>{};
  final Map<int, _PageTranslationState> _pageStates =
      <int, _PageTranslationState>{};

  int _requestGeneration = 0;
  int _activePrefetchSessionToken = -1;
  String _activePrefetchChapterUri = '';
  String _followingChaptersQueuedForUri = '';

  bool _collapsed = false;
  bool _headerVisible = true;
  bool _appearanceOpen = false;
  int _manualPageOffset = 0;

  // 译文框内滚动门控状态：头部隐藏后，下一次手势/滚轮才滚动正文。
  bool _blockScrollDownUntilPointerUp = false;
  DateTime? _wheelHideCooldownUntil;
  Timer? _wheelCooldownTimer;
  int? _activePointerId;
  double _pointerDragAccumDy = 0;

  // 交互拖拽定位与实时预览值（拖拽结束后再持久化，避免高频写盘）。
  double? _liveFontSize;
  double? _liveOpacity;
  double? _liveMaxHeightRatio;
  Offset? _desktopOffset;
  bool _pillOnRight = true;
  double? _pillTop;
  double? _pillDraggingLeft;

  AiTranslationPreferences _lastConfig = const AiTranslationPreferences();

  bool get _inWheelCooldown {
    final DateTime? until = _wheelHideCooldownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  bool get _shouldBlockScrollDown =>
      _headerVisible || _blockScrollDownUntilPointerUp || _inWheelCooldown;

  @override
  void initState() {
    super.initState();
    _lastConfig = widget.preferencesController.aiTranslationPreferences;
    widget.preferencesController.addListener(_handlePreferencesChanged);
    _scheduleDisplayedPages(immediate: true);
  }

  @override
  void didUpdateWidget(covariant ReaderTranslationOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferencesController != widget.preferencesController) {
      oldWidget.preferencesController.removeListener(_handlePreferencesChanged);
      widget.preferencesController.addListener(_handlePreferencesChanged);
    }
    final bool chapterChanged = oldWidget.page.uri != widget.page.uri;
    final bool indicesChanged = !listEquals(
      oldWidget.visiblePageIndices,
      widget.visiblePageIndices,
    );
    final bool lengthChanged =
        oldWidget.page.imageUrls.length != widget.page.imageUrls.length;
    if (chapterChanged) {
      _resetPrefetchState();
      _manualPageOffset = 0;
    } else if (indicesChanged && widget.visiblePageIndices.isNotEmpty) {
      _manualPageOffset = 0;
    }
    if (chapterChanged || indicesChanged || lengthChanged) {
      _resetBodyScroll();
      _scheduleDisplayedPages(immediate: false);
    }
  }

  @override
  void dispose() {
    _cancelAllActiveRequests();
    _wheelCooldownTimer?.cancel();
    _resetPrefetchState();
    _bodyScrollController.dispose();
    widget.preferencesController.removeListener(_handlePreferencesChanged);
    super.dispose();
  }

  void _cancelAllActiveRequests() {
    for (final Timer timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    for (final Timer timer in _loadingRevealTimers.values) {
      timer.cancel();
    }
    _loadingRevealTimers.clear();
    for (final StreamSubscription<String> sub in _streamSubscriptions.values) {
      unawaited(sub.cancel());
    }
    _streamSubscriptions.clear();
  }

  void _resetPrefetchState() {
    _activePrefetchSessionToken = -1;
    _activePrefetchChapterUri = '';
    _followingChaptersQueuedForUri = '';
    MangaTranslationService.instance.cancelPrefetch();
  }

  void _resetBodyScroll() {
    if (_bodyScrollController.hasClients &&
        _bodyScrollController.offset != 0) {
      _bodyScrollController.jumpTo(0);
    }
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
      _cancelAllActiveRequests();
      _resetPrefetchState();
      _requestGeneration += 1;
      setState(() {
        _pageStates.clear();
      });
      return;
    }
    if (configChanged) {
      _resetPrefetchState();
      _scheduleDisplayedPages(immediate: true);
    } else if (prefetchChanged) {
      _resetPrefetchState();
      _prefetchNextPages();
    } else {
      setState(() {});
    }
  }

  String get _comicPathKey => UriKeys.rawPathKey(widget.page.catalogHref);

  String get _chapterPathKey => UriKeys.rawPathKey(widget.page.uri);

  List<int> _resolvedDisplayIndices() {
    final int total = widget.page.imageUrls.length;
    if (total == 0) return const <int>[];
    final List<int> base = widget.visiblePageIndices
        .where((int i) => i >= 0 && i < total)
        .toList(growable: false);
    if (base.isEmpty) {
      if (_manualPageOffset == 0) return const <int>[];
      return <int>[(_manualPageOffset).clamp(0, total - 1)];
    }
    if (_manualPageOffset == 0) {
      return base;
    }
    final int anchor = _manualPageOffset < 0 ? base.first : base.last;
    final int shifted = (anchor + _manualPageOffset).clamp(0, total - 1);
    return <int>[shifted];
  }

  String _imageUrlFor(int index) {
    final List<String> urls = widget.page.imageUrls;
    if (index < 0 || index >= urls.length) return '';
    return urls[index].trim();
  }

  void _stepManualPage(int delta) {
    final int total = widget.page.imageUrls.length;
    if (total <= 1) return;
    final List<int> current = _resolvedDisplayIndices();
    if (current.isEmpty) return;
    final List<int> base = widget.visiblePageIndices
        .where((int i) => i >= 0 && i < total)
        .toList(growable: false);
    if (base.isEmpty) return;

    final int targetIndex = delta < 0
        ? (current.first - 1).clamp(0, total - 1)
        : (current.last + 1).clamp(0, total - 1);
    if (current.length == 1 && current.first == targetIndex) return;

    final int nextOffset;
    if (base.contains(targetIndex) && base.length == 1) {
      nextOffset = 0;
    } else if (targetIndex < base.first) {
      nextOffset = targetIndex - base.first;
    } else if (targetIndex > base.last) {
      nextOffset = targetIndex - base.last;
    } else {
      nextOffset = 0;
    }
    if (nextOffset == _manualPageOffset) return;
    setState(() {
      _manualPageOffset = nextOffset;
    });
    _resetBodyScroll();
    _scheduleDisplayedPages(immediate: true);
  }

  void _resetManualPageOffset() {
    if (_manualPageOffset == 0) return;
    setState(() {
      _manualPageOffset = 0;
    });
    _resetBodyScroll();
    _scheduleDisplayedPages(immediate: true);
  }

  void _prefetchNextPages() {
    if (_manualPageOffset != 0) return;
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled ||
        !prefs.isConfigured ||
        prefs.prefetchMode == AiTranslationPrefetchMode.disabled) {
      _resetPrefetchState();
      return;
    }
    final List<String> urls = widget.page.imageUrls;
    final List<int> displayed = _resolvedDisplayIndices();
    final int currentIndex = displayed.isEmpty ? -1 : displayed.last;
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

  void _scheduleDisplayedPages({
    required bool immediate,
    bool forceRefresh = false,
  }) {
    _cancelAllActiveRequests();
    final int generation = ++_requestGeneration;
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled || !prefs.isConfigured) {
      return;
    }
    final List<int> indices = _resolvedDisplayIndices();
    if (indices.isEmpty) {
      return;
    }

    final Map<int, _PageTranslationState> syncReady =
        <int, _PageTranslationState>{};
    final List<int> needAsync = <int>[];

    for (final int pageIndex in indices) {
      final String imageUrl = _imageUrlFor(pageIndex);
      if (imageUrl.isEmpty) {
        syncReady[pageIndex] = const _PageTranslationState();
        continue;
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
          syncReady[pageIndex] = _PageTranslationState(
            isLoading: false,
            translatedText: memCached,
          );
          continue;
        }
      }
      needAsync.add(pageIndex);
    }

    if (syncReady.isNotEmpty || forceRefresh) {
      setState(() {
        _pageStates.removeWhere((int key, _) => !indices.contains(key));
        _pageStates.addAll(syncReady);
        if (forceRefresh) {
          for (final int pageIndex in needAsync) {
            _pageStates[pageIndex] = const _PageTranslationState(
              isLoading: true,
            );
          }
        }
      });
    } else {
      // 仅保留与当前展示页相关的旧状态；不立刻清屏，避免 SQLite 命中时闪烁。
      _pageStates.removeWhere(
        (int key, _) => !indices.contains(key) && _pageStates.length > 4,
      );
    }

    if (needAsync.isEmpty) {
      _prefetchNextPages();
      return;
    }

    for (final int pageIndex in needAsync) {
      final String imageUrl = _imageUrlFor(pageIndex);
      if (forceRefresh) {
        if (immediate) {
          _startStreamingForPage(
            generation: generation,
            pageIndex: pageIndex,
            imageUrl: imageUrl,
            forceRefresh: true,
          );
        } else {
          _debounceTimers[pageIndex] = Timer(_pageChangeDebounce, () {
            if (!mounted || generation != _requestGeneration) return;
            _startStreamingForPage(
              generation: generation,
              pageIndex: pageIndex,
              imageUrl: imageUrl,
              forceRefresh: true,
            );
          });
        }
        continue;
      }

      // 延迟 90ms 再切加载态：SQLite 命中通常只需 1~8ms，直接无缝替换零闪烁。
      _loadingRevealTimers[pageIndex] = Timer(_loadingRevealDelay, () {
        if (!mounted || generation != _requestGeneration) return;
        final _PageTranslationState? existing = _pageStates[pageIndex];
        if (existing != null &&
            !existing.isLoading &&
            (existing.translatedText ?? '').isNotEmpty) {
          return;
        }
        setState(() {
          _pageStates[pageIndex] = const _PageTranslationState(isLoading: true);
        });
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
              if (!mounted || generation != _requestGeneration) return;
              _loadingRevealTimers.remove(pageIndex)?.cancel();
              if (dbCached != null) {
                setState(() {
                  _pageStates.removeWhere(
                    (int key, _) => !indices.contains(key),
                  );
                  _pageStates[pageIndex] = _PageTranslationState(
                    isLoading: false,
                    translatedText: dbCached,
                  );
                });
                _checkPrefetchReady(indices);
                return;
              }
              setState(() {
                _pageStates.removeWhere((int key, _) => !indices.contains(key));
                _pageStates[pageIndex] = const _PageTranslationState(
                  isLoading: true,
                );
              });
              if (immediate) {
                _startStreamingForPage(
                  generation: generation,
                  pageIndex: pageIndex,
                  imageUrl: imageUrl,
                  forceRefresh: false,
                );
              } else {
                _debounceTimers[pageIndex] = Timer(_pageChangeDebounce, () {
                  if (!mounted || generation != _requestGeneration) return;
                  _startStreamingForPage(
                    generation: generation,
                    pageIndex: pageIndex,
                    imageUrl: imageUrl,
                    forceRefresh: false,
                  );
                });
              }
            }),
      );
    }
  }

  void _startStreamingForPage({
    required int generation,
    required int pageIndex,
    required String imageUrl,
    required bool forceRefresh,
  }) {
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    if (!prefs.enabled || !prefs.isConfigured || imageUrl.isEmpty) {
      return;
    }
    unawaited(_streamSubscriptions.remove(pageIndex)?.cancel());
    if (mounted) {
      setState(() {
        _pageStates[pageIndex] = _PageTranslationState(
          isLoading: true,
          translatedText: forceRefresh
              ? null
              : _pageStates[pageIndex]?.translatedText,
        );
      });
    }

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
    _streamSubscriptions[pageIndex] = stream.listen(
      (String partialText) {
        if (!mounted || generation != _requestGeneration) return;
        setState(() {
          _pageStates[pageIndex] = _PageTranslationState(
            isLoading: true,
            translatedText: partialText,
          );
        });
      },
      onError: (Object error) {
        if (!mounted || generation != _requestGeneration) return;
        setState(() {
          _pageStates[pageIndex] = _PageTranslationState(
            isLoading: false,
            errorMessage: error.toString(),
          );
        });
      },
      onDone: () {
        if (!mounted || generation != _requestGeneration) return;
        final _PageTranslationState current =
            _pageStates[pageIndex] ?? const _PageTranslationState();
        setState(() {
          _pageStates[pageIndex] = current.copyWith(isLoading: false);
        });
        if (current.errorMessage == null) {
          _checkPrefetchReady(_resolvedDisplayIndices());
        }
      },
      cancelOnError: true,
    );
  }

  void _checkPrefetchReady(List<int> displayedIndices) {
    final bool allDone = displayedIndices.every((int i) {
      final _PageTranslationState? s = _pageStates[i];
      return s != null && !s.isLoading && s.errorMessage == null;
    });
    if (allDone) {
      _prefetchNextPages();
    }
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

  void _hideHeaderFromPointer() {
    if (!_headerVisible) return;
    setState(() {
      _headerVisible = false;
      _appearanceOpen = false;
      _blockScrollDownUntilPointerUp = true;
    });
  }

  void _hideHeaderFromWheel() {
    if (!_headerVisible) return;
    _wheelCooldownTimer?.cancel();
    _wheelHideCooldownUntil = DateTime.now().add(_wheelHideCooldown);
    setState(() {
      _headerVisible = false;
      _appearanceOpen = false;
    });
    _wheelCooldownTimer = Timer(_wheelHideCooldown, () {
      if (!mounted) return;
      setState(() {
        _wheelHideCooldownUntil = null;
      });
    });
  }

  void _showHeader() {
    if (_headerVisible) return;
    _wheelCooldownTimer?.cancel();
    _wheelHideCooldownUntil = null;
    setState(() {
      _headerVisible = true;
    });
  }

  void _handleBodyPointerDown(PointerDownEvent event) {
    _activePointerId = event.pointer;
    _pointerDragAccumDy = 0;
  }

  void _handleBodyPointerMove(PointerMoveEvent event) {
    if (_activePointerId != event.pointer) return;
    final double dy = event.delta.dy;
    if (dy == 0) return;
    if (_pointerDragAccumDy != 0 && dy.sign != _pointerDragAccumDy.sign) {
      _pointerDragAccumDy = 0;
    }
    _pointerDragAccumDy += dy;
    // dy < 0 表示手指上滑（向下翻）：先隐藏头部，本次滑动不滚动正文。
    if (_headerVisible && _pointerDragAccumDy <= -16) {
      _pointerDragAccumDy = 0;
      _hideHeaderFromPointer();
      return;
    }
    // dy > 0 表示手指下滑（向上翻）：重新显示头部。
    if (!_headerVisible && _pointerDragAccumDy >= 20) {
      _pointerDragAccumDy = 0;
      _showHeader();
    }
  }

  void _handleBodyPointerUpOrCancel() {
    _activePointerId = null;
    _pointerDragAccumDy = 0;
    if (_blockScrollDownUntilPointerUp) {
      setState(() {
        _blockScrollDownUntilPointerUp = false;
      });
    }
  }

  void _handleBodyPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final double dy = event.scrollDelta.dy;
    if (dy > 0 && _headerVisible) {
      _hideHeaderFromWheel();
    } else if (dy < 0 && !_headerVisible) {
      _showHeader();
    }
  }

  void _updateAppearancePrefs({
    double? fontSize,
    double? opacity,
    double? maxHeightRatio,
    AiTranslationDockPosition? dockPosition,
  }) {
    unawaited(
      widget.preferencesController.updateAiTranslationPreferences(
        (AiTranslationPreferences current) => current.copyWith(
          overlayFontSize: fontSize,
          overlayOpacity: opacity,
          overlayMaxHeightRatio: maxHeightRatio,
          dockPosition: dockPosition,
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
    final List<int> displayIndices = _resolvedDisplayIndices();
    final bool anyLoading = displayIndices.any(
      (int i) => _pageStates[i]?.isLoading ?? false,
    );
    final String pageBadgeLabel = _formatPageBadge(displayIndices, totalPages);

    final double fontSize = _liveFontSize ?? prefs.overlayFontSize;
    final double opacity = _liveOpacity ?? prefs.overlayOpacity;
    final double maxHeightRatio =
        _liveMaxHeightRatio ?? prefs.overlayMaxHeightRatio;

    Widget wrapSuppressed(Widget child) {
      return IgnorePointer(
        ignoring: widget.suppressed,
        child: AnimatedOpacity(
          opacity: widget.suppressed ? 0 : 1,
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOutCubic,
          child: child,
        ),
      );
    }

    if (_collapsed) {
      final double minTop = viewPadding.top + 44;
      final double maxTop = math.max(
        minTop,
        screenSize.height - viewPadding.bottom - 52,
      );
      final double defaultTop = isWide
          ? viewPadding.top + 52
          : (prefs.dockPosition == AiTranslationDockPosition.top
                ? viewPadding.top + 52
                : screenSize.height - viewPadding.bottom - 92);
      final double currentTop = (_pillTop ?? defaultTop).clamp(minTop, maxTop);
      const double approxPillWidth = 98;
      final double maxLeft = math.max(
        12.0,
        screenSize.width - approxPillWidth - 12.0,
      );
      final double restedLeft = _pillOnRight ? maxLeft : 12.0;
      final double currentLeft = (_pillDraggingLeft ?? restedLeft).clamp(
        12.0,
        maxLeft,
      );
      return Positioned(
        top: currentTop,
        left: _pillDraggingLeft != null
            ? currentLeft
            : (_pillOnRight ? null : 12),
        right: _pillDraggingLeft != null ? null : (_pillOnRight ? 12 : null),
        child: wrapSuppressed(
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) {
              _pillDraggingLeft = restedLeft;
            },
            onPanUpdate: (DragUpdateDetails details) {
              setState(() {
                _pillTop = (currentTop + details.delta.dy).clamp(
                  minTop,
                  maxTop,
                );
                _pillDraggingLeft =
                    ((_pillDraggingLeft ?? restedLeft) + details.delta.dx)
                        .clamp(12.0, maxLeft);
              });
            },
            onPanEnd: (DragEndDetails details) {
              final double vx = details.velocity.pixelsPerSecond.dx;
              final double finalLeft = _pillDraggingLeft ?? restedLeft;
              final bool snapRight = vx.abs() > 220
                  ? vx > 0
                  : (finalLeft + approxPillWidth * 0.5) >= screenSize.width * 0.5;
              setState(() {
                _pillOnRight = snapRight;
                _pillDraggingLeft = null;
              });
            },
            onPanCancel: () {
              if (_pillDraggingLeft != null) {
                setState(() => _pillDraggingLeft = null);
              }
            },
            child: _buildCollapsedPill(
              colorScheme: colorScheme,
              opacity: opacity,
              isLoading: anyLoading,
              label: totalPages > 0 ? '译文 $pageBadgeLabel' : '译文',
            ),
          ),
        ),
      );
    }

    final Widget card = _buildExpandedCard(
      context: context,
      colorScheme: colorScheme,
      prefs: prefs,
      displayIndices: displayIndices,
      totalPages: totalPages,
      pageBadgeLabel: pageBadgeLabel,
      anyLoading: anyLoading,
      isWide: isWide,
      fontSize: fontSize,
      opacity: opacity,
      screenSize: screenSize,
    );

    if (isWide) {
      final double maxHeight = (screenSize.height - viewPadding.top - 72).clamp(
        220.0,
        520.0,
      );
      final double maxLeft = math.max(
        12.0,
        screenSize.width - _desktopCardWidth - 12.0,
      );
      final double minTop = viewPadding.top + 12.0;
      final double maxTop = math.max(minTop, screenSize.height - 120.0);
      final Offset defaultOffset = Offset(
        math.max(12.0, screenSize.width - _desktopCardWidth - 16.0),
        viewPadding.top + 48.0,
      );
      final Offset offset = Offset(
        (_desktopOffset?.dx ?? defaultOffset.dx).clamp(12.0, maxLeft),
        (_desktopOffset?.dy ?? defaultOffset.dy).clamp(minTop, maxTop),
      );
      return Positioned(
        left: offset.dx,
        top: offset.dy,
        width: _desktopCardWidth,
        child: wrapSuppressed(
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: card,
          ),
        ),
      );
    }

    final double maxPanelHeight = (screenSize.height * maxHeightRatio).clamp(
      140.0,
      math.max(200.0, screenSize.height * 0.58),
    );
    final bool dockTop = prefs.dockPosition == AiTranslationDockPosition.top;
    return Positioned(
      left: 12,
      right: 12,
      top: dockTop ? viewPadding.top + 42 : null,
      bottom: dockTop ? null : viewPadding.bottom + 12,
      child: wrapSuppressed(
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxPanelHeight),
          child: card,
        ),
      ),
    );
  }

  String _formatPageBadge(List<int> indices, int totalPages) {
    if (totalPages <= 0 || indices.isEmpty) return '--/--';
    if (indices.length == 1) {
      return '${indices.first + 1}/$totalPages';
    }
    return '${indices.first + 1}-${indices.last + 1}/$totalPages';
  }

  Widget _buildCollapsedPill({
    required ColorScheme colorScheme,
    required double opacity,
    required bool isLoading,
    required String label,
  }) {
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
                color: colorScheme.surface.withValues(alpha: opacity),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: colorScheme.outlineVariant.withValues(alpha: 0.55),
                ),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.14),
                    blurRadius: 14,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (isLoading)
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
                    label,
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

  Widget _buildMobileResizeHandle({
    required ColorScheme colorScheme,
    required Size screenSize,
    required bool dockTop,
    required double currentMaxHeightRatio,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: !_headerVisible ? _showHeader : null,
      onVerticalDragUpdate: (DragUpdateDetails details) {
        if (screenSize.height <= 0) return;
        final double deltaRatio =
            (dockTop ? details.delta.dy : -details.delta.dy) /
            screenSize.height;
        final double base = _liveMaxHeightRatio ?? currentMaxHeightRatio;
        setState(() {
          _liveMaxHeightRatio = (base + deltaRatio).clamp(
            AiTranslationPreferences.minOverlayMaxHeightRatio,
            AiTranslationPreferences.maxOverlayMaxHeightRatio,
          );
        });
      },
      onVerticalDragEnd: (_) {
        final double? ratio = _liveMaxHeightRatio;
        if (ratio != null) {
          _updateAppearancePrefs(maxHeightRatio: ratio);
        }
      },
      child: SizedBox(
        height: 14,
        child: Center(
          child: Container(
            width: 30,
            height: 3.5,
            decoration: BoxDecoration(
              color: colorScheme.onSurface.withValues(alpha: 0.24),
              borderRadius: BorderRadius.circular(999),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildExpandedCard({
    required BuildContext context,
    required ColorScheme colorScheme,
    required AiTranslationPreferences prefs,
    required List<int> displayIndices,
    required int totalPages,
    required String pageBadgeLabel,
    required bool anyLoading,
    required bool isWide,
    required double fontSize,
    required double opacity,
    required Size screenSize,
  }) {
    final bool dockTop = prefs.dockPosition == AiTranslationDockPosition.top;
    final bool canStepPrev =
        totalPages > 1 &&
        displayIndices.isNotEmpty &&
        displayIndices.first > 0;
    final bool canStepNext =
        totalPages > 1 &&
        displayIndices.isNotEmpty &&
        displayIndices.last < totalPages - 1;

    Widget headerContent = Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: EdgeInsets.fromLTRB(12, isWide ? 6 : 2, 4, 6),
          child: Row(
            children: <Widget>[
              if (anyLoading)
                SizedBox(
                  width: 15,
                  height: 15,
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
              if (totalPages > 0)
                _buildPageStepper(
                  colorScheme: colorScheme,
                  label: pageBadgeLabel,
                  canStepPrev: canStepPrev,
                  canStepNext: canStepNext,
                )
              else
                Text(
                  '译文',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: colorScheme.onSurface,
                  ),
                ),
              const Spacer(),
              IconButton(
                tooltip: '重新翻译',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                padding: EdgeInsets.zero,
                iconSize: 17,
                onPressed: anyLoading || displayIndices.isEmpty
                    ? null
                    : () => _scheduleDisplayedPages(
                        immediate: true,
                        forceRefresh: true,
                      ),
                icon: const Icon(Icons.refresh_rounded),
              ),
              IconButton(
                tooltip: '外观调节',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                padding: EdgeInsets.zero,
                iconSize: 17,
                style: _appearanceOpen
                    ? IconButton.styleFrom(
                        foregroundColor: colorScheme.primary,
                      )
                    : null,
                onPressed: () =>
                    setState(() => _appearanceOpen = !_appearanceOpen),
                icon: const Icon(Icons.text_fields_rounded),
              ),
              IconButton(
                tooltip: '翻译设置',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                padding: EdgeInsets.zero,
                iconSize: 17,
                onPressed: _openSettingsPage,
                icon: const Icon(Icons.tune_rounded),
              ),
              IconButton(
                tooltip: '收起',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                padding: EdgeInsets.zero,
                iconSize: 18,
                onPressed: () => setState(() {
                  _collapsed = true;
                  _appearanceOpen = false;
                }),
                icon: Icon(
                  isWide
                      ? Icons.chevron_right_rounded
                      : (dockTop
                            ? Icons.keyboard_arrow_up_rounded
                            : Icons.keyboard_arrow_down_rounded),
                ),
              ),
            ],
          ),
        ),
        ClipRect(
          child: AnimatedSize(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _appearanceOpen
                ? _buildAppearanceStrip(
                    colorScheme: colorScheme,
                    fontSize: fontSize,
                    opacity: opacity,
                    dockPosition: prefs.dockPosition,
                    isWide: isWide,
                  )
                : const SizedBox.shrink(),
          ),
        ),
        Divider(
          height: 1,
          color: colorScheme.outlineVariant.withValues(alpha: 0.4),
        ),
      ],
    );

    if (isWide) {
      headerContent = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanUpdate: (DragUpdateDetails details) {
          final EdgeInsets vp = MediaQuery.viewPaddingOf(context);
          final double maxLeft = math.max(
            12.0,
            screenSize.width - _desktopCardWidth - 12.0,
          );
          final double minTop = vp.top + 12.0;
          final double maxTop = math.max(minTop, screenSize.height - 120.0);
          final Offset base =
              _desktopOffset ??
              Offset(
                math.max(12.0, screenSize.width - _desktopCardWidth - 16.0),
                vp.top + 48.0,
              );
          setState(() {
            _desktopOffset = Offset(
              (base.dx + details.delta.dx).clamp(12.0, maxLeft),
              (base.dy + details.delta.dy).clamp(minTop, maxTop),
            );
          });
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: headerContent,
        ),
      );
    }

    final Widget scrollableBody = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handleBodyPointerDown,
      onPointerMove: _handleBodyPointerMove,
      onPointerUp: (_) => _handleBodyPointerUpOrCancel(),
      onPointerCancel: (_) => _handleBodyPointerUpOrCancel(),
      onPointerSignal: _handleBodyPointerSignal,
      child: Stack(
        children: <Widget>[
          SingleChildScrollView(
            controller: _bodyScrollController,
            physics: _HeaderGatedScrollPhysics(
              blockScrollDown: _shouldBlockScrollDown,
              parent: const AlwaysScrollableScrollPhysics(
                parent: BouncingScrollPhysics(),
              ),
            ),
            padding: EdgeInsets.fromLTRB(
              14,
              _headerVisible ? 10 : (isWide ? 11 : 6),
              14,
              isWide ? 12 : (dockTop ? 6 : 12),
            ),
            child: _buildBody(
              context: context,
              colorScheme: colorScheme,
              displayIndices: displayIndices,
              fontSize: fontSize,
            ),
          ),
          if (!_headerVisible && anyLoading)
            Positioned(
              top: 6,
              right: 10,
              child: IgnorePointer(
                child: SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: colorScheme.primary.withValues(alpha: 0.8),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: Container(
            decoration: BoxDecoration(
              color: colorScheme.surface.withValues(alpha: opacity),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: colorScheme.outlineVariant.withValues(alpha: 0.5),
              ),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (!isWide && !dockTop)
                  _buildMobileResizeHandle(
                    colorScheme: colorScheme,
                    screenSize: screenSize,
                    dockTop: false,
                    currentMaxHeightRatio: prefs.overlayMaxHeightRatio,
                  ),
                ClipRect(
                  child: AnimatedSize(
                    duration: const Duration(milliseconds: 150),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topCenter,
                    child: AnimatedOpacity(
                      opacity: _headerVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 120),
                      child: _headerVisible
                          ? headerContent
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
                Flexible(fit: FlexFit.loose, child: scrollableBody),
                if (!isWide && dockTop)
                  _buildMobileResizeHandle(
                    colorScheme: colorScheme,
                    screenSize: screenSize,
                    dockTop: true,
                    currentMaxHeightRatio: prefs.overlayMaxHeightRatio,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPageStepper({
    required ColorScheme colorScheme,
    required String label,
    required bool canStepPrev,
    required bool canStepNext,
  }) {
    final bool isManual = _manualPageOffset != 0;
    return Container(
      decoration: BoxDecoration(
        color: isManual
            ? colorScheme.primaryContainer.withValues(alpha: 0.72)
            : colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          InkWell(
            onTap: canStepPrev ? () => _stepManualPage(-1) : null,
            borderRadius: BorderRadius.circular(999),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
              child: Icon(
                Icons.chevron_left_rounded,
                size: 16,
                color: colorScheme.onSurface.withValues(
                  alpha: canStepPrev ? 0.76 : 0.25,
                ),
              ),
            ),
          ),
          GestureDetector(
            onTap: isManual ? _resetManualPageOffset : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: isManual
                      ? colorScheme.onPrimaryContainer
                      : colorScheme.onSurface.withValues(alpha: 0.78),
                ),
              ),
            ),
          ),
          InkWell(
            onTap: canStepNext ? () => _stepManualPage(1) : null,
            borderRadius: BorderRadius.circular(999),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
              child: Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: colorScheme.onSurface.withValues(
                  alpha: canStepNext ? 0.76 : 0.25,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAppearanceStrip({
    required ColorScheme colorScheme,
    required double fontSize,
    required double opacity,
    required AiTranslationDockPosition dockPosition,
    required bool isWide,
  }) {
    final TextStyle labelStyle = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w700,
      color: colorScheme.onSurface.withValues(alpha: 0.72),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              SizedBox(width: 36, child: Text('字号', style: labelStyle)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                  ),
                  child: Slider(
                    value: fontSize,
                    min: AiTranslationPreferences.minOverlayFontSize,
                    max: AiTranslationPreferences.maxOverlayFontSize,
                    divisions: 15,
                    onChanged: (double v) => setState(() => _liveFontSize = v),
                    onChangeEnd: (double v) {
                      _liveFontSize = null;
                      _updateAppearancePrefs(fontSize: v);
                    },
                  ),
                ),
              ),
              SizedBox(
                width: 30,
                child: Text(
                  fontSize.toStringAsFixed(0),
                  textAlign: TextAlign.right,
                  style: labelStyle,
                ),
              ),
            ],
          ),
          Row(
            children: <Widget>[
              SizedBox(width: 36, child: Text('透明', style: labelStyle)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                  ),
                  child: Slider(
                    value: opacity,
                    min: AiTranslationPreferences.minOverlayOpacity,
                    max: AiTranslationPreferences.maxOverlayOpacity,
                    onChanged: (double v) => setState(() => _liveOpacity = v),
                    onChangeEnd: (double v) {
                      _liveOpacity = null;
                      _updateAppearancePrefs(opacity: v);
                    },
                  ),
                ),
              ),
              SizedBox(
                width: 30,
                child: Text(
                  '${(opacity * 100).round()}%',
                  textAlign: TextAlign.right,
                  style: labelStyle,
                ),
              ),
            ],
          ),
          if (!isWide)
            Row(
              children: <Widget>[
                SizedBox(width: 36, child: Text('位置', style: labelStyle)),
                const SizedBox(width: 6),
                ChoiceChip(
                  label: const Text('底部', style: TextStyle(fontSize: 11.5)),
                  visualDensity: VisualDensity.compact,
                  selected: dockPosition == AiTranslationDockPosition.bottom,
                  onSelected: (_) => _updateAppearancePrefs(
                    dockPosition: AiTranslationDockPosition.bottom,
                  ),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text('顶部', style: TextStyle(fontSize: 11.5)),
                  visualDensity: VisualDensity.compact,
                  selected: dockPosition == AiTranslationDockPosition.top,
                  onSelected: (_) => _updateAppearancePrefs(
                    dockPosition: AiTranslationDockPosition.top,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildBody({
    required BuildContext context,
    required ColorScheme colorScheme,
    required List<int> displayIndices,
    required double fontSize,
  }) {
    if (displayIndices.isEmpty) {
      return Text(
        '当前页面没有可翻译的漫画图片。',
        style: TextStyle(
          fontSize: fontSize,
          color: colorScheme.onSurface.withValues(alpha: 0.65),
        ),
      );
    }

    if (displayIndices.length == 1) {
      return _buildSinglePageBody(
        colorScheme: colorScheme,
        pageIndex: displayIndices.first,
        fontSize: fontSize,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < displayIndices.length; i++) ...<Widget>[
          if (i > 0) ...<Widget>[
            const SizedBox(height: 10),
            Divider(
              height: 1,
              color: colorScheme.outlineVariant.withValues(alpha: 0.35),
            ),
            const SizedBox(height: 10),
          ],
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              '第 ${displayIndices[i] + 1} 页（${(i == 0) == widget.isRightToLeft ? '右' : '左'}）',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: colorScheme.primary,
              ),
            ),
          ),
          _buildSinglePageBody(
            colorScheme: colorScheme,
            pageIndex: displayIndices[i],
            fontSize: fontSize,
          ),
        ],
      ],
    );
  }

  Widget _buildSinglePageBody({
    required ColorScheme colorScheme,
    required int pageIndex,
    required double fontSize,
  }) {
    final _PageTranslationState state =
        _pageStates[pageIndex] ?? const _PageTranslationState(isLoading: true);
    final String rawText = (state.translatedText ?? '').trim();

    if (state.errorMessage != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            state.errorMessage!,
            style: TextStyle(
              fontSize: fontSize,
              height: 1.45,
              color: colorScheme.error,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              FilledButton.tonalIcon(
                onPressed: () => _scheduleDisplayedPages(
                  immediate: true,
                  forceRefresh: true,
                ),
                icon: const Icon(Icons.refresh_rounded, size: 15),
                label: const Text('重试'),
              ),
              OutlinedButton.icon(
                onPressed: _openSettingsPage,
                icon: const Icon(Icons.tune_rounded, size: 15),
                label: const Text('检查配置'),
              ),
            ],
          ),
        ],
      );
    }

    final MangaTranslationDocument? doc = rawText.isEmpty
        ? null
        : (state.isLoading
              ? MangaTranslationDocument.parseStreaming(rawText)
              : MangaTranslationDocument.parseFinal(rawText));

    if (state.isLoading && (doc == null || doc.items.isEmpty)) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 15,
              height: 15,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colorScheme.primary,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '正在翻译第 ${pageIndex + 1} 页…',
                style: TextStyle(
                  fontSize: fontSize,
                  color: colorScheme.onSurface.withValues(alpha: 0.72),
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (doc == null) {
      return Text(
        '等待翻译第 ${pageIndex + 1} 页…',
        style: TextStyle(
          fontSize: fontSize,
          color: colorScheme.onSurface.withValues(alpha: 0.62),
        ),
      );
    }

    if (doc.items.isEmpty) {
      return Text(
        '本页无对白文字',
        style: TextStyle(
          fontSize: fontSize,
          color: colorScheme.onSurface.withValues(alpha: 0.58),
        ),
      );
    }

    int dialogueNumber = 0;
    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (int i = 0; i < doc.items.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(height: 6),
            _buildTranslationItemWidget(
              doc.items[i],
              dialogueIndex:
                  doc.items[i].type == MangaTranslationItemType.dialogue
                  ? ++dialogueNumber
                  : null,
              colorScheme: colorScheme,
              fontSize: fontSize,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTranslationItemWidget(
    MangaTranslationItem item, {
    required int? dialogueIndex,
    required ColorScheme colorScheme,
    required double fontSize,
  }) {
    final bool isSfx = item.type == MangaTranslationItemType.sfx;
    final bool isNarration = item.type == MangaTranslationItemType.narration;

    final String badgeText = switch (item.type) {
      MangaTranslationItemType.dialogue => '${dialogueIndex ?? 1}',
      MangaTranslationItemType.narration => '旁白',
      MangaTranslationItemType.sfx => '音效',
    };
    final Color badgeBg = switch (item.type) {
      MangaTranslationItemType.dialogue => colorScheme.primaryContainer
          .withValues(alpha: 0.72),
      MangaTranslationItemType.narration => colorScheme.secondaryContainer
          .withValues(alpha: 0.78),
      MangaTranslationItemType.sfx => colorScheme.surfaceContainerHighest
          .withValues(alpha: 0.72),
    };
    final Color badgeFg = switch (item.type) {
      MangaTranslationItemType.dialogue => colorScheme.onPrimaryContainer,
      MangaTranslationItemType.narration => colorScheme.onSecondaryContainer,
      MangaTranslationItemType.sfx => colorScheme.onSurface.withValues(
        alpha: 0.64,
      ),
    };
    final TextStyle textStyle = TextStyle(
      fontSize: isSfx ? (fontSize - 1.0).clamp(10.5, 18.0) : fontSize,
      height: 1.55,
      fontStyle: isNarration ? FontStyle.italic : FontStyle.normal,
      color: isSfx
          ? colorScheme.onSurface.withValues(alpha: 0.7)
          : colorScheme.onSurface,
    );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          margin: EdgeInsets.only(top: (fontSize * 0.18).clamp(1.5, 4.0)),
          padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1),
          decoration: BoxDecoration(
            color: badgeBg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            badgeText,
            style: TextStyle(
              fontSize: (fontSize - 2.5).clamp(9.5, 13.0),
              fontWeight: FontWeight.w800,
              height: 1.2,
              color: badgeFg,
            ),
          ),
        ),
        const SizedBox(width: 7),
        Expanded(child: Text(item.text, style: textStyle)),
      ],
    );
  }
}
