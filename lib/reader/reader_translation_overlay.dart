import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/gestures.dart'
    show
        DragStartBehavior,
        GestureBinding,
        PanGestureRecognizer,
        PointerDeviceKind,
        PointerScrollEvent,
        PointerSignalEvent,
        TapGestureRecognizer,
        VelocityTracker;
import 'package:flutter/material.dart';
import 'package:reader/models/app_preferences.dart';
import 'package:reader/models/manga_translation_result.dart';
import 'package:reader/models/page_models.dart';
import 'package:reader/services/app_preferences_controller.dart';
import 'package:reader/services/manga_translation_cache_store.dart';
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

class _HeaderGatedScrollPhysics extends ClampingScrollPhysics {
  const _HeaderGatedScrollPhysics({
    required this.shouldBlockScrollDown,
    super.parent,
  });

  final bool Function() shouldBlockScrollDown;

  @override
  _HeaderGatedScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return _HeaderGatedScrollPhysics(
      shouldBlockScrollDown: shouldBlockScrollDown,
      parent: buildParent(ancestor),
    );
  }

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) {
    // offset < 0 表示手指向滑（向下翻内容）：头部未隐藏前禁止正文下滚。
    if (shouldBlockScrollDown() && offset < 0) {
      return 0.0;
    }
    return super.applyPhysicsToUserOffset(position, offset);
  }

  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    // value > position.pixels 表示尝试向下滚动（如鼠标滚轮）。
    if (shouldBlockScrollDown() && value > position.pixels) {
      return value - position.pixels;
    }
    return super.applyBoundaryConditions(position, value);
  }

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    // 头部隐藏手势抬手时掐断向下惯性飞滑，防止松手后正文自己往下滚。
    if (shouldBlockScrollDown() && velocity > 0) {
      return null;
    }
    return super.createBallisticSimulation(position, velocity);
  }
}

class _ReaderTranslationOverlayState extends State<ReaderTranslationOverlay> {
  static const Duration _pageChangeDebounce = Duration(milliseconds: 450);
  static const Duration _wheelHideCooldown = Duration(milliseconds: 260);
  static const double _desktopCardWidth = 344;

  final ScrollController _bodyScrollController = ScrollController();
  final Map<int, Timer> _debounceTimers = <int, Timer>{};
  final Map<int, ValueListenable<MangaPageLiveState>> _watchedPageStates =
      <int, ValueListenable<MangaPageLiveState>>{};
  final Set<int> _probingSqlitePages = <int>{};

  int _requestGeneration = 0;
  int _activePrefetchSessionToken = -1;
  String _activePrefetchChapterUri = '';
  String _followingChaptersQueuedForUri = '';

  bool _collapsed = false;
  bool _headerVisible = true;
  bool _appearanceOpen = false;
  int _manualPageOffset = 0;

  // 译文框内滚动门控状态：
  // 1) 向下翻：先隐藏头部，本次手势/冷却期内不滚动正文，下次再滚；
  // 2) 向上翻：先正常滚回顶部停住卡一下，已在顶部后再次上拉/滚轮才显示头部。
  bool _blockScrollDownUntilPointerUp = false;
  bool _pointerStartedAtTop = true;
  DateTime? _wheelHideCooldownUntil;
  DateTime? _wheelTopCooldownUntil;
  Timer? _wheelCooldownTimer;
  int? _activePointerId;
  double _pointerDragAccumDy = 0;
  bool _horizontalSwipeActive = false;
  double _horizontalDragOffset = 0;

  // 交互拖拽定位与实时预览值（拖拽结束后再持久化，避免高频写盘）。
  double? _liveFontSize;
  double? _liveOpacity;
  Offset? _desktopOffset;
  Offset? _desktopDragStartOffset;
  Offset? _desktopDragStartPointer;
  bool _pillOnRight = true;
  double? _pillTop;

  AiTranslationPreferences _lastConfig = const AiTranslationPreferences();

  bool get _inWheelCooldown {
    final DateTime? until = _wheelHideCooldownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  bool get _inWheelTopCooldown {
    final DateTime? until = _wheelTopCooldownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  bool get _isBodyAtTop =>
      !_bodyScrollController.hasClients || _bodyScrollController.offset <= 0.5;

  bool get _shouldBlockScrollDown =>
      _headerVisible || _blockScrollDownUntilPointerUp || _inWheelCooldown;

  @override
  void initState() {
    super.initState();
    _lastConfig = widget.preferencesController.aiTranslationPreferences;
    widget.preferencesController.addListener(_handlePreferencesChanged);
    _scheduleDisplayedPages(immediate: true, fromInitState: true);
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
    if (widget.suppressed && !oldWidget.suppressed) {
      _handleBodyPointerUpOrCancel(immediate: true);
    }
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
    _cancelPendingTimers();
    _detachWatchedPages();
    _wheelCooldownTimer?.cancel();
    _resetPrefetchState();
    _bodyScrollController.dispose();
    widget.preferencesController.removeListener(_handlePreferencesChanged);
    super.dispose();
  }

  void _cancelPendingTimers() {
    for (final Timer timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    _probingSqlitePages.clear();
  }

  void _detachWatchedPages() {
    for (final ValueListenable<MangaPageLiveState> listenable
        in _watchedPageStates.values) {
      listenable.removeListener(_handleWatchedPageChanged);
    }
    _watchedPageStates.clear();
  }

  void _rebindWatchedPages(List<int> indices, AiTranslationPreferences prefs) {
    _detachWatchedPages();
    if (!prefs.enabled || !prefs.isConfigured) {
      return;
    }
    for (final int pageIndex in indices) {
      final String imageUrl = _imageUrlFor(pageIndex);
      if (imageUrl.isEmpty) continue;
      final ValueListenable<MangaPageLiveState> listenable =
          MangaTranslationService.instance.watchPageState(
            chapterPathKey: _chapterPathKey,
            pageIndex: pageIndex,
            imageUrl: imageUrl,
            preferences: prefs,
          );
      listenable.addListener(_handleWatchedPageChanged);
      _watchedPageStates[pageIndex] = listenable;
    }
  }

  void _handleWatchedPageChanged() {
    if (!mounted) return;
    setState(() {});
    _checkPrefetchReady(_resolvedDisplayIndices());
  }

  bool _isPageBusy(int pageIndex) {
    final MangaPageLiveState? live = _watchedPageStates[pageIndex]?.value;
    if (live != null && live.isLoading) return true;
    return _debounceTimers.containsKey(pageIndex);
  }

  void _resetPrefetchState() {
    _activePrefetchSessionToken = -1;
    _activePrefetchChapterUri = '';
    _followingChaptersQueuedForUri = '';
    MangaTranslationService.instance.cancelPrefetch();
  }

  void _resetBodyScroll() {
    if (_bodyScrollController.hasClients && _bodyScrollController.offset != 0) {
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
        next.customPrompt != _lastConfig.customPrompt ||
        next.thinkingMode != _lastConfig.thinkingMode;
    final bool prefetchChanged =
        next.prefetchMode != _lastConfig.prefetchMode ||
        next.prefetchPageCount != _lastConfig.prefetchPageCount ||
        next.prefetchChapterCount != _lastConfig.prefetchChapterCount ||
        next.prefetchConcurrency != _lastConfig.prefetchConcurrency;
    _lastConfig = next;
    if (!mounted) return;
    if (!next.enabled || !next.isConfigured) {
      _cancelPendingTimers();
      _detachWatchedPages();
      _resetPrefetchState();
      _requestGeneration += 1;
      setState(() {});
      return;
    }
    if (configChanged) {
      _resetPrefetchState();
      _scheduleDisplayedPages(immediate: true, retryErrors: true);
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
        comicTitle: widget.page.comicTitle,
        chapterPathKey: _chapterPathKey,
        chapterTitle: widget.page.chapterTitle,
        preferences: prefs,
        referer: widget.page.uri,
      );
    } else {
      sessionToken = MangaTranslationService.instance.startPrefetchSession(
        targets: targets,
        comicPathKey: _comicPathKey,
        comicTitle: widget.page.comicTitle,
        chapterPathKey: _chapterPathKey,
        chapterTitle: widget.page.chapterTitle,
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
        comicTitle: nextPage.comicTitle.isNotEmpty
            ? nextPage.comicTitle
            : widget.page.comicTitle,
        chapterPathKey: UriKeys.rawPathKey(nextPage.uri),
        chapterTitle: nextPage.chapterTitle,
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
    bool retryErrors = false,
    bool fromInitState = false,
  }) {
    _cancelPendingTimers();
    final int generation = ++_requestGeneration;
    final AiTranslationPreferences prefs =
        widget.preferencesController.aiTranslationPreferences;
    final List<int> indices = _resolvedDisplayIndices();
    _rebindWatchedPages(indices, prefs);

    if (!prefs.enabled || !prefs.isConfigured || indices.isEmpty) {
      if (!fromInitState && mounted) {
        setState(() {});
      }
      return;
    }

    bool allReadySync = true;
    for (final int pageIndex in indices) {
      final String imageUrl = _imageUrlFor(pageIndex);
      if (imageUrl.isEmpty) continue;

      if (forceRefresh) {
        allReadySync = false;
        if (immediate) {
          _triggerPageRequest(
            pageIndex: pageIndex,
            imageUrl: imageUrl,
            prefs: prefs,
            forceRefresh: true,
          );
        } else {
          _debounceTimers[pageIndex] = Timer(_pageChangeDebounce, () {
            if (!mounted || generation != _requestGeneration) return;
            _debounceTimers.remove(pageIndex);
            _triggerPageRequest(
              pageIndex: pageIndex,
              imageUrl: imageUrl,
              prefs: prefs,
              forceRefresh: true,
            );
          });
        }
        continue;
      }

      final MangaPageLiveState live =
          _watchedPageStates[pageIndex]?.value ?? const MangaPageLiveState();
      if (live.status == MangaPageLiveStatus.completed) {
        continue;
      }
      if (live.status == MangaPageLiveStatus.loading) {
        // 该页正在后台预翻或刚才点过「重新翻译」正在流式生成中：
        // 直接复用全局状态监听，绝不覆盖成旧缓存，也不重复发请求。
        allReadySync = false;
        continue;
      }
      if (live.status == MangaPageLiveStatus.error && !retryErrors) {
        allReadySync = false;
        continue;
      }

      allReadySync = false;
      _probingSqlitePages.add(pageIndex);
      unawaited(
        MangaTranslationService.instance
            .loadCachedRecord(
              chapterPathKey: _chapterPathKey,
              pageIndex: pageIndex,
              imageUrl: imageUrl,
              preferences: prefs,
            )
            .then((MangaTranslationRecord? dbHit) {
              if (!mounted || generation != _requestGeneration) return;
              _probingSqlitePages.remove(pageIndex);
              final MangaPageLiveState currentLive =
                  _watchedPageStates[pageIndex]?.value ??
                  const MangaPageLiveState();
              if (dbHit != null ||
                  currentLive.status == MangaPageLiveStatus.completed ||
                  currentLive.status == MangaPageLiveStatus.loading) {
                setState(() {});
                _checkPrefetchReady(_resolvedDisplayIndices());
                return;
              }
              if (immediate) {
                _triggerPageRequest(
                  pageIndex: pageIndex,
                  imageUrl: imageUrl,
                  prefs: prefs,
                  forceRefresh: false,
                );
              } else {
                _debounceTimers[pageIndex] = Timer(_pageChangeDebounce, () {
                  if (!mounted || generation != _requestGeneration) return;
                  _debounceTimers.remove(pageIndex);
                  _triggerPageRequest(
                    pageIndex: pageIndex,
                    imageUrl: imageUrl,
                    prefs: prefs,
                    forceRefresh: false,
                  );
                });
                setState(() {});
              }
            }),
      );
    }

    if (!fromInitState && mounted) {
      setState(() {});
    }
    if (allReadySync) {
      _prefetchNextPages();
    }
  }

  void _triggerPageRequest({
    required int pageIndex,
    required String imageUrl,
    required AiTranslationPreferences prefs,
    required bool forceRefresh,
  }) {
    if (!prefs.enabled || !prefs.isConfigured || imageUrl.isEmpty) {
      return;
    }
    MangaTranslationService.instance
        .requestPageTranslation(
          comicPathKey: _comicPathKey,
          comicTitle: widget.page.comicTitle,
          chapterPathKey: _chapterPathKey,
          chapterTitle: widget.page.chapterTitle,
          pageIndex: pageIndex,
          imageUrl: imageUrl,
          preferences: prefs,
          referer: widget.page.uri,
          forceRefresh: forceRefresh,
        )
        .ignore();
  }

  void _checkPrefetchReady(List<int> displayedIndices) {
    if (displayedIndices.isEmpty) return;
    final bool allDone = displayedIndices.every((int i) {
      if (_imageUrlFor(i).isEmpty) return true;
      final MangaPageLiveState? s = _watchedPageStates[i]?.value;
      return s != null && s.status == MangaPageLiveStatus.completed;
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
    _pointerStartedAtTop = false;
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
    _wheelTopCooldownUntil = null;
    setState(() {
      _headerVisible = true;
    });
  }

  void _handleBodyPointerDown(PointerDownEvent event) {
    _activePointerId = event.pointer;
    _pointerDragAccumDy = 0;
    _horizontalSwipeActive = false;
    _blockScrollDownUntilPointerUp = false;
    _pointerStartedAtTop = _isBodyAtTop;
  }

  void _handleBodyPointerMove(PointerMoveEvent event) {
    if (_activePointerId != event.pointer) return;
    if (_horizontalSwipeActive) return;
    final double dx = event.delta.dx;
    final double dy = event.delta.dy;
    if (dx.abs() > dy.abs() * 1.2) {
      _pointerDragAccumDy = 0;
      return;
    }
    if (!_isBodyAtTop) {
      _pointerStartedAtTop = false;
    }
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
    // dy > 0 表示手指下滑（向上翻）：必须按下时已在顶部且当前仍在顶部，才弹回头部；
    // 若从下方一路滚到顶，先停在顶部卡一下，下次继续上拉才显示头部。
    if (!_headerVisible &&
        _pointerStartedAtTop &&
        _isBodyAtTop &&
        _pointerDragAccumDy >= 20) {
      _pointerDragAccumDy = 0;
      _showHeader();
    }
  }

  void _handleBodyPointerUpOrCancel({bool immediate = false}) {
    _activePointerId = null;
    _pointerDragAccumDy = 0;
    _pointerStartedAtTop = false;
    if (immediate) {
      _horizontalSwipeActive = false;
      if (_horizontalDragOffset != 0) {
        if (mounted) {
          setState(() => _horizontalDragOffset = 0);
        } else {
          _horizontalDragOffset = 0;
        }
      }
    }
    if (!_blockScrollDownUntilPointerUp) return;
    if (immediate) {
      _blockScrollDownUntilPointerUp = false;
      return;
    }
    // 延迟到当前 PointerUp 事件派发完毕后的微任务再解锁：
    // 确保同步触发的 goBallistic/createBallisticSimulation 仍看到锁定状态并掐断惯性。
    scheduleMicrotask(() {
      if (!mounted) return;
      _blockScrollDownUntilPointerUp = false;
    });
  }

  void _handleBodyHorizontalDragStart(DragStartDetails details) {
    _horizontalSwipeActive = true;
    _pointerDragAccumDy = 0;
    if (_horizontalDragOffset != 0) {
      setState(() => _horizontalDragOffset = 0);
    }
  }

  void _handleBodyHorizontalDragUpdate(
    DragUpdateDetails details, {
    required bool canStepPrev,
    required bool canStepNext,
  }) {
    final double rawNext = _horizontalDragOffset + details.delta.dx;
    final bool blockedEdge =
        (rawNext > 0 && !canStepPrev) || (rawNext < 0 && !canStepNext);
    final double next = blockedEdge
        ? (_horizontalDragOffset + details.delta.dx * 0.28).clamp(-28.0, 28.0)
        : rawNext.clamp(-120.0, 120.0);
    if (next != _horizontalDragOffset) {
      setState(() => _horizontalDragOffset = next);
    }
  }

  void _handleBodyHorizontalDragEnd(
    DragEndDetails details, {
    required bool canStepPrev,
    required bool canStepNext,
  }) {
    final double offset = _horizontalDragOffset;
    final double velocity = details.primaryVelocity ?? 0;
    _horizontalSwipeActive = false;
    if (_horizontalDragOffset != 0) {
      setState(() => _horizontalDragOffset = 0);
    }
    if ((offset <= -44 || velocity <= -280) && canStepNext) {
      _stepManualPage(1);
    } else if ((offset >= 44 || velocity >= 280) && canStepPrev) {
      _stepManualPage(-1);
    }
  }

  void _handleBodyHorizontalDragCancel() {
    _horizontalSwipeActive = false;
    if (_horizontalDragOffset != 0 && mounted) {
      setState(() => _horizontalDragOffset = 0);
    } else {
      _horizontalDragOffset = 0;
    }
  }

  void _handleBodyPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final double dy = event.scrollDelta.dy;
    if (dy > 0 && _shouldBlockScrollDown) {
      // 在 Scrollable 处理前抢占滚轮事件：先藏头部/处于冷却期内不滚动正文。
      GestureBinding.instance.pointerSignalResolver.register(event, (_) {
        if (_headerVisible) {
          _hideHeaderFromWheel();
        }
      });
      return;
    }
    if (dy < 0 && !_headerVisible) {
      if (!_isBodyAtTop) {
        // 还没滚到顶：正常往上滚，并开启触顶短暂冷却，防止滚到顶瞬间直接弹头。
        _wheelTopCooldownUntil = DateTime.now().add(_wheelHideCooldown);
        return;
      }
      if (!_inWheelTopCooldown) {
        _showHeader();
      }
    }
  }

  void _updateAppearancePrefs({
    double? fontSize,
    double? opacity,
    AiTranslationDockPosition? dockPosition,
  }) {
    unawaited(
      widget.preferencesController.updateAiTranslationPreferences(
        (AiTranslationPreferences current) => current.copyWith(
          overlayFontSize: fontSize,
          overlayOpacity: opacity,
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
    final bool anyLoading = displayIndices.any(_isPageBusy);
    final String pageBadgeLabel = _formatPageBadge(displayIndices, totalPages);

    final double fontSize = _liveFontSize ?? prefs.overlayFontSize;
    final double opacity = _liveOpacity ?? prefs.overlayOpacity;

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
      return _DraggableTranslationBubble(
        screenSize: screenSize,
        viewPadding: viewPadding,
        isWide: isWide,
        dockTop: prefs.dockPosition == AiTranslationDockPosition.top,
        initialOnRight: _pillOnRight,
        initialTop: _pillTop,
        suppressed: widget.suppressed,
        colorScheme: colorScheme,
        opacity: opacity,
        isLoading: anyLoading,
        label: totalPages > 0 ? '译文 $pageBadgeLabel' : '译文',
        onTap: () => setState(() => _collapsed = false),
        onPositionSettled: (bool onRight, double top) {
          _pillOnRight = onRight;
          _pillTop = top;
        },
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
      final double availableHeight = math.max(
        220.0,
        screenSize.height - viewPadding.top - 72.0,
      );
      final double desktopHeight = (screenSize.height * 0.42).clamp(
        260.0,
        math.max(260.0, math.min(400.0, availableHeight)),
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
        height: desktopHeight,
        child: wrapSuppressed(card),
      );
    }

    final double panelHeight = (screenSize.height * 0.26).clamp(180.0, 240.0);
    final bool dockTop = prefs.dockPosition == AiTranslationDockPosition.top;
    return Positioned(
      left: 12,
      right: 12,
      top: dockTop ? viewPadding.top + 42 : null,
      bottom: dockTop ? null : viewPadding.bottom + 14,
      height: panelHeight,
      child: wrapSuppressed(card),
    );
  }

  String _formatPageBadge(List<int> indices, int totalPages) {
    if (totalPages <= 0 || indices.isEmpty) return '--/--';
    if (indices.length == 1) {
      return '${indices.first + 1}/$totalPages';
    }
    return '${indices.first + 1}-${indices.last + 1}/$totalPages';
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
        totalPages > 1 && displayIndices.isNotEmpty && displayIndices.first > 0;
    final bool canStepNext =
        totalPages > 1 &&
        displayIndices.isNotEmpty &&
        displayIndices.last < totalPages - 1;

    Widget headerContent = Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.translate_rounded,
                size: 16,
                color: colorScheme.primary,
              ),
              const SizedBox(width: 6),
              if (totalPages > 0)
                _buildPageBadge(colorScheme: colorScheme, label: pageBadgeLabel)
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
                    ? IconButton.styleFrom(foregroundColor: colorScheme.primary)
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
                onPressed: () {
                  _handleBodyPointerUpOrCancel(immediate: true);
                  setState(() {
                    _collapsed = true;
                    _appearanceOpen = false;
                  });
                },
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
        dragStartBehavior: DragStartBehavior.down,
        onPanDown: (DragDownDetails details) {
          final EdgeInsets vp = MediaQuery.viewPaddingOf(context);
          _desktopDragStartOffset =
              _desktopOffset ??
              Offset(
                math.max(12.0, screenSize.width - _desktopCardWidth - 16.0),
                vp.top + 48.0,
              );
          _desktopDragStartPointer = details.globalPosition;
        },
        onPanUpdate: (DragUpdateDetails details) {
          final EdgeInsets vp = MediaQuery.viewPaddingOf(context);
          final double maxLeft = math.max(
            12.0,
            screenSize.width - _desktopCardWidth - 12.0,
          );
          final double minTop = vp.top + 12.0;
          final double maxTop = math.max(minTop, screenSize.height - 120.0);
          final Offset startOffset =
              _desktopDragStartOffset ??
              _desktopOffset ??
              Offset(
                math.max(12.0, screenSize.width - _desktopCardWidth - 16.0),
                vp.top + 48.0,
              );
          final Offset startPointer =
              _desktopDragStartPointer ?? details.globalPosition;
          final Offset delta = details.globalPosition - startPointer;
          setState(() {
            _desktopOffset = Offset(
              (startOffset.dx + delta.dx).clamp(12.0, maxLeft),
              (startOffset.dy + delta.dy).clamp(minTop, maxTop),
            );
          });
        },
        onPanEnd: (_) {
          _desktopDragStartOffset = null;
          _desktopDragStartPointer = null;
        },
        onPanCancel: () {
          _desktopDragStartOffset = null;
          _desktopDragStartPointer = null;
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
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: totalPages > 1
            ? _handleBodyHorizontalDragStart
            : null,
        onHorizontalDragUpdate: totalPages > 1
            ? (DragUpdateDetails details) => _handleBodyHorizontalDragUpdate(
                details,
                canStepPrev: canStepPrev,
                canStepNext: canStepNext,
              )
            : null,
        onHorizontalDragEnd: totalPages > 1
            ? (DragEndDetails details) => _handleBodyHorizontalDragEnd(
                details,
                canStepPrev: canStepPrev,
                canStepNext: canStepNext,
              )
            : null,
        onHorizontalDragCancel: totalPages > 1
            ? _handleBodyHorizontalDragCancel
            : null,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double minBodyHeight = constraints.hasBoundedHeight
                ? math.max(0.0, constraints.maxHeight)
                : 0.0;
            return SizedBox.expand(
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(
                  context,
                ).copyWith(overscroll: false),
                child: SingleChildScrollView(
                  controller: _bodyScrollController,
                  physics: _HeaderGatedScrollPhysics(
                    shouldBlockScrollDown: () => _shouldBlockScrollDown,
                  ),
                  child: Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerSignal: _handleBodyPointerSignal,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: minBodyHeight),
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: Transform.translate(
                          offset: Offset(_horizontalDragOffset * 0.32, 0),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              14,
                              _headerVisible ? 10 : 12,
                              14,
                              14,
                            ),
                            child: _buildBody(
                              context: context,
                              colorScheme: colorScheme,
                              displayIndices: displayIndices,
                              fontSize: fontSize,
                              targetLanguage: prefs.targetLanguage,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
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
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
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
                Expanded(child: scrollableBody),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPageBadge({
    required ColorScheme colorScheme,
    required String label,
  }) {
    final bool isManual = _manualPageOffset != 0;
    return GestureDetector(
      onTap: isManual ? _resetManualPageOffset : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: isManual
              ? colorScheme.primaryContainer.withValues(alpha: 0.72)
              : colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(999),
        ),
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
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            height: 30,
            child: Row(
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
                      onChanged: (double v) =>
                          setState(() => _liveFontSize = v),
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
          ),
          SizedBox(
            height: 30,
            child: Row(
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
          ),
          if (!isWide)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: <Widget>[
                  SizedBox(width: 36, child: Text('位置', style: labelStyle)),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    label: const Text('底部', style: TextStyle(fontSize: 11.5)),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: dockPosition == AiTranslationDockPosition.bottom,
                    onSelected: (_) => _updateAppearancePrefs(
                      dockPosition: AiTranslationDockPosition.bottom,
                    ),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('顶部', style: TextStyle(fontSize: 11.5)),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: dockPosition == AiTranslationDockPosition.top,
                    onSelected: (_) => _updateAppearancePrefs(
                      dockPosition: AiTranslationDockPosition.top,
                    ),
                  ),
                ],
              ),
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
    required String targetLanguage,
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
        targetLanguage: targetLanguage,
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
            targetLanguage: targetLanguage,
          ),
        ],
      ],
    );
  }

  Widget _buildSinglePageBody({
    required ColorScheme colorScheme,
    required int pageIndex,
    required double fontSize,
    required String targetLanguage,
  }) {
    final MangaPageLiveState state =
        _watchedPageStates[pageIndex]?.value ?? const MangaPageLiveState();
    if (state.status == MangaPageLiveStatus.idle &&
        _probingSqlitePages.contains(pageIndex)) {
      // 本地 SQLite 缓存毫秒级查询窗口内不闪出加载转圈，命中缓存时无缝直出。
      return const SizedBox.shrink();
    }
    final bool isBusy = _isPageBusy(pageIndex);
    final String rawText = (state.translatedText ?? '').trim();

    if (state.status == MangaPageLiveStatus.error &&
        state.errorMessage != null) {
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
        : (isBusy
              ? MangaTranslationDocument.parseStreaming(rawText)
              : MangaTranslationDocument.parseFinal(rawText));

    if (isBusy && (doc == null || doc.items.isEmpty)) {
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
              targetLanguage: targetLanguage,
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
    required String targetLanguage,
  }) {
    final bool isSfx = item.type == MangaTranslationItemType.sfx;
    final bool isNarration = item.type == MangaTranslationItemType.narration;
    final String displayText =
        MangaTranslationService.convertTextForTargetLanguage(
          item.text,
          targetLanguage: targetLanguage,
        );

    final String badgeText = switch (item.type) {
      MangaTranslationItemType.dialogue => '${dialogueIndex ?? 1}',
      MangaTranslationItemType.narration => '旁白',
      MangaTranslationItemType.sfx => '音效',
    };
    final Color badgeBg = switch (item.type) {
      MangaTranslationItemType.dialogue =>
        colorScheme.primaryContainer.withValues(alpha: 0.72),
      MangaTranslationItemType.narration =>
        colorScheme.secondaryContainer.withValues(alpha: 0.78),
      MangaTranslationItemType.sfx =>
        colorScheme.surfaceContainerHighest.withValues(alpha: 0.72),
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
        Expanded(child: Text(displayText, style: textStyle)),
      ],
    );
  }
}

/// 低阈值拖拽识别器：把 Flutter 默认的 36dp PanSlop 降到 6dp，
/// 同时保留轻点展开手势，让悬浮气泡一拖即动、1:1 跟手。
class _LowSlopPanGestureRecognizer extends PanGestureRecognizer {
  _LowSlopPanGestureRecognizer({super.debugOwner});

  static const double _panThreshold = 6.0;

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    return globalDistanceMoved.abs() > _panThreshold;
  }
}

class _DraggableTranslationBubble extends StatefulWidget {
  const _DraggableTranslationBubble({
    required this.screenSize,
    required this.viewPadding,
    required this.isWide,
    required this.dockTop,
    required this.initialOnRight,
    required this.initialTop,
    required this.suppressed,
    required this.colorScheme,
    required this.opacity,
    required this.isLoading,
    required this.label,
    required this.onTap,
    required this.onPositionSettled,
  });

  final Size screenSize;
  final EdgeInsets viewPadding;
  final bool isWide;
  final bool dockTop;
  final bool initialOnRight;
  final double? initialTop;
  final bool suppressed;
  final ColorScheme colorScheme;
  final double opacity;
  final bool isLoading;
  final String label;
  final VoidCallback onTap;
  final void Function(bool onRight, double top) onPositionSettled;

  @override
  State<_DraggableTranslationBubble> createState() =>
      _DraggableTranslationBubbleState();
}

class _DraggableTranslationBubbleState
    extends State<_DraggableTranslationBubble>
    with SingleTickerProviderStateMixin {
  static const double _edgeMargin = 12.0;

  final GlobalKey _pillKey = GlobalKey();
  final ValueNotifier<Offset?> _positionNotifier = ValueNotifier<Offset?>(null);
  final ValueNotifier<bool> _pressedNotifier = ValueNotifier<bool>(false);

  late final AnimationController _snapController;
  late bool _onRight;
  late double _restedTop;
  Size _pillSize = const Size(98, 36);

  Offset _dragStartPillPos = Offset.zero;
  Offset _dragStartPointerGlobal = Offset.zero;
  VelocityTracker? _globalVelocityTracker;
  Offset _snapFrom = Offset.zero;
  Offset _snapTo = Offset.zero;

  double get _minTop => widget.viewPadding.top + 44.0;

  double get _maxTop => math.max(
    _minTop,
    widget.screenSize.height -
        widget.viewPadding.bottom -
        _pillSize.height -
        12.0,
  );

  double get _maxLeft => math.max(
    _edgeMargin,
    widget.screenSize.width - _pillSize.width - _edgeMargin,
  );

  double get _defaultTop => widget.isWide
      ? widget.viewPadding.top + 52.0
      : (widget.dockTop
            ? widget.viewPadding.top + 52.0
            : widget.screenSize.height - widget.viewPadding.bottom - 92.0);

  double get _clampedRestedTop => _restedTop.clamp(_minTop, _maxTop);

  @override
  void initState() {
    super.initState();
    _onRight = widget.initialOnRight;
    _restedTop = (widget.initialTop ?? _defaultTop).clamp(_minTop, _maxTop);
    _snapController =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 220),
          )
          ..addListener(_handleSnapTick)
          ..addStatusListener(_handleSnapStatus);
    _scheduleSizeMeasure();
  }

  @override
  void didUpdateWidget(covariant _DraggableTranslationBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    _restedTop = _restedTop.clamp(_minTop, _maxTop);
    if (oldWidget.label != widget.label ||
        oldWidget.isLoading != widget.isLoading) {
      _scheduleSizeMeasure();
    }
    if (widget.suppressed && !oldWidget.suppressed) {
      _pressedNotifier.value = false;
      final Offset? activePos = _positionNotifier.value;
      if (activePos != null && !_snapController.isAnimating) {
        _animateSnapFrom(activePos);
      }
    }
    if (oldWidget.screenSize != widget.screenSize &&
        _positionNotifier.value != null &&
        !_snapController.isAnimating) {
      _positionNotifier.value = _clampOffset(_positionNotifier.value!);
    }
  }

  @override
  void dispose() {
    _snapController.dispose();
    _positionNotifier.dispose();
    _pressedNotifier.dispose();
    super.dispose();
  }

  void _scheduleSizeMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _measurePillSize();
    });
  }

  void _measurePillSize() {
    final RenderObject? ro = _pillKey.currentContext?.findRenderObject();
    if (ro is RenderBox &&
        ro.hasSize &&
        ro.size.width > 0 &&
        ro.size.height > 0) {
      _pillSize = ro.size;
    }
  }

  Offset _computeRestedOffset() {
    final double left = _onRight ? _maxLeft : _edgeMargin;
    return Offset(left, _clampedRestedTop);
  }

  Offset _clampOffset(Offset raw) {
    return Offset(
      raw.dx.clamp(_edgeMargin, _maxLeft),
      raw.dy.clamp(_minTop, _maxTop),
    );
  }

  void _handleSnapTick() {
    final double t = Curves.easeOutCubic.transform(_snapController.value);
    _positionNotifier.value = Offset.lerp(_snapFrom, _snapTo, t);
  }

  void _handleSnapStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _positionNotifier.value = null;
      widget.onPositionSettled(_onRight, _restedTop);
    }
  }

  void _animateSnapFrom(Offset current, {Offset velocity = Offset.zero}) {
    _measurePillSize();
    final double vx = velocity.dx;
    final double vy = velocity.dy;
    final bool snapRight = vx.abs() > 260
        ? vx > 0
        : (current.dx + _pillSize.width * 0.5) >= widget.screenSize.width * 0.5;
    final double targetLeft = snapRight ? _maxLeft : _edgeMargin;
    final double targetTop = (current.dy + (vy * 0.08).clamp(-64.0, 64.0))
        .clamp(_minTop, _maxTop);
    final Offset target = Offset(targetLeft, targetTop);
    _onRight = snapRight;
    _restedTop = targetTop;

    if ((current - target).distance < 0.5) {
      _snapController.stop();
      _positionNotifier.value = null;
      widget.onPositionSettled(_onRight, _restedTop);
      return;
    }

    _snapFrom = current;
    _snapTo = target;
    _snapController.forward(from: 0);
  }

  void _handlePanDown(DragDownDetails details) {
    _measurePillSize();
    if (_snapController.isAnimating) {
      _snapController.stop();
    }
    _dragStartPillPos = _positionNotifier.value ?? _computeRestedOffset();
    _dragStartPointerGlobal = details.globalPosition;
    _globalVelocityTracker = VelocityTracker.withKind(PointerDeviceKind.touch);
    _pressedNotifier.value = true;
  }

  void _handlePanStart(DragStartDetails details) {
    if (details.sourceTimeStamp != null) {
      _globalVelocityTracker?.addPosition(
        details.sourceTimeStamp!,
        details.globalPosition,
      );
    }
    final Offset delta = details.globalPosition - _dragStartPointerGlobal;
    _positionNotifier.value = _clampOffset(_dragStartPillPos + delta);
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    if (details.sourceTimeStamp != null) {
      _globalVelocityTracker?.addPosition(
        details.sourceTimeStamp!,
        details.globalPosition,
      );
    }
    final Offset delta = details.globalPosition - _dragStartPointerGlobal;
    _positionNotifier.value = _clampOffset(_dragStartPillPos + delta);
  }

  void _handlePanEnd(DragEndDetails details) {
    _pressedNotifier.value = false;
    final Offset velocity =
        _globalVelocityTracker?.getVelocity().pixelsPerSecond ??
        details.velocity.pixelsPerSecond;
    _globalVelocityTracker = null;
    final Offset current = _positionNotifier.value ?? _computeRestedOffset();
    _animateSnapFrom(current, velocity: velocity);
  }

  void _handlePanCancel() {
    _pressedNotifier.value = false;
    _globalVelocityTracker = null;
    final Offset? activePos = _positionNotifier.value;
    if (activePos != null && !_snapController.isAnimating) {
      _animateSnapFrom(activePos);
    }
  }

  void _handleTap() {
    _pressedNotifier.value = false;
    if (_snapController.isAnimating) {
      _snapController.stop();
      _positionNotifier.value = null;
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = widget.colorScheme;
    final double pillAlpha = math.max(widget.opacity, 0.88).clamp(0.82, 0.98);

    final Widget pillContent = IgnorePointer(
      ignoring: widget.suppressed,
      child: AnimatedOpacity(
        opacity: widget.suppressed ? 0 : 1,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOutCubic,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            TapGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                  () => TapGestureRecognizer(debugOwner: this),
                  (TapGestureRecognizer instance) {
                    instance.onTap = _handleTap;
                  },
                ),
            _LowSlopPanGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<
                  _LowSlopPanGestureRecognizer
                >(() => _LowSlopPanGestureRecognizer(debugOwner: this), (
                  _LowSlopPanGestureRecognizer instance,
                ) {
                  instance
                    ..dragStartBehavior = DragStartBehavior.down
                    ..onDown = _handlePanDown
                    ..onStart = _handlePanStart
                    ..onUpdate = _handlePanUpdate
                    ..onEnd = _handlePanEnd
                    ..onCancel = _handlePanCancel;
                }),
          },
          child: ValueListenableBuilder<bool>(
            valueListenable: _pressedNotifier,
            builder: (BuildContext context, bool pressed, Widget? child) {
              return AnimatedScale(
                scale: pressed ? 1.04 : 1.0,
                duration: const Duration(milliseconds: 90),
                curve: Curves.easeOutCubic,
                child: child,
              );
            },
            child: Container(
              key: _pillKey,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHigh.withValues(
                  alpha: pillAlpha,
                ),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: colorScheme.outlineVariant.withValues(alpha: 0.6),
                ),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.16),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (widget.isLoading)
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
                    widget.label,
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

    return ValueListenableBuilder<Offset?>(
      valueListenable: _positionNotifier,
      child: pillContent,
      builder: (BuildContext context, Offset? activePos, Widget? child) {
        if (activePos != null) {
          return Positioned(
            left: activePos.dx,
            top: activePos.dy,
            child: child!,
          );
        }
        return Positioned(
          top: _clampedRestedTop,
          left: _onRight ? null : _edgeMargin,
          right: _onRight ? _edgeMargin : null,
          child: child!,
        );
      },
    );
  }
}
