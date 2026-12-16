import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:qvp_flutter/qvp_flutter.dart';
import '../core/app_state.dart';
import '../core/highlighting_controller.dart';
import '../core/mushaf_palette.dart';
import '../core/platform_utils.dart';
import '../maglis/maglis_controller.dart';
import 'mushaf_overlays.dart';
import 'mushaf_provider.dart';

export 'mushaf_provider.dart';

/// Single-view Mushaf architecture matching Native Android (MainActivity.kt).
///
/// Instead of mounting multi-page PageViews and competing gesture recognizers,
/// this view hosts a single [QvpPageView] with native swipe fling detection
/// and instant zero-latency page transitions.
class MushafView extends StatefulWidget {
  final HighlightingController controller;
  final bool isRecording;
  final bool showBottomPageNumber;

  const MushafView({
    super.key,
    required this.controller,
    required this.isRecording,
    this.showBottomPageNumber = true,
  });

  static bool get isSyncingSurah => MushafProvider.instance.isSyncingSurah;
  static set isSyncingSurah(bool v) =>
      MushafProvider.instance.isSyncingSurah = v;

  static void preloadData() => MushafProvider.instance.preloadData();

  static (int surah, int ayah)? getFirstAyahOnPage(int pageNumber) =>
      MushafProvider.instance.getFirstAyahOnPage(pageNumber);

  static int? getDominantSurahOnPage(int pageNumber) =>
      MushafProvider.instance.getDominantSurahOnPage(pageNumber);

  static int? getPageForAyah(int surah, int ayah) =>
      MushafProvider.instance.getPageForAyah(surah, ayah);

  static bool isAyahOnPage({
    required int pageNumber,
    required int surah,
    required int ayah,
  }) =>
      MushafProvider.instance.isAyahOnPage(
        pageNumber: pageNumber,
        surah: surah,
        ayah: ayah,
      );

  static MushafWordRef? getLastWordOnPage(int pageNumber) =>
      MushafProvider.instance.getLastWordOnPage(pageNumber);

  static Future<void> ensureActiveAyahOnCurrentPage({
    required HighlightingController controller,
    int? pageNumber,
  }) =>
      MushafProvider.instance.ensureActiveAyahOnCurrentPage(
        controller: controller,
        pageNumber: pageNumber,
      );

  @override
  State<MushafView> createState() => _MushafViewState();
}

class _MushafViewState extends State<MushafView>
    with SingleTickerProviderStateMixin {
  int _currentPage = 1;
  QvpPage? _currentPageObject;
  bool _isLoading = true;
  final FocusNode _focusNode = FocusNode();
  (int surah, int ayah)? _navigationTargetAyah;
  Timer? _savePositionDebounce;

  // Auto-advance state during live recitation
  int? _lastAdvancedSurah;
  bool _isAdvancingSurah = false;
  int? _lastProgressSurah;
  int? _lastProgressAyah;
  int? _lastProgressWord;
  int? _lastProgressRev;

  // Interactive PageController driving train-style horizontal page transitions
  late PageController _pageController;
  bool _isProgrammaticScroll = false;
  int _pageNavigationEpoch = 0;

  void _onScrollEnd() {
    MushafProvider.instance.isPageScrolling.value = false;
    // Programmatic transitions settle in their own completion callback. An
    // intermediate scroll-end must not commit a stale page during a retarget.
    if (!_isProgrammaticScroll) _settleOnPage(_currentPage);
  }

  // Audio spinner animation & fine-grained layer repaint triggers
  late final AnimationController _spinnerController;
  final ValueNotifier<int> _underlayRepaintTrigger = ValueNotifier<int>(0);
  final ValueNotifier<int> _staticRepaintTrigger = ValueNotifier<int>(0);
  final ValueNotifier<int> _overlayRepaintTrigger = ValueNotifier<int>(0);
  late final Listenable _underlayRepaintListenable;
  late final Listenable _overlayRepaintListenable;
  final ValueNotifier<List<int>> _yellowWordsNotifier =
      ValueNotifier<List<int>>(const []);

  ({
    bool onPage,
    int surah,
    int? ayah,
    int? lead,
    int rev,
    bool recording,
  })? _lastUnderlayState;
  ({bool buffering, bool playing, int? surah, int? ayah})?
      _lastAudioOverlayState;

  List<int> _lastHiddenWords = const [];
  bool _hasMasks = false;

  // Keyboard navigation: Left = Next page (+1 in RTL), Right = Prev page (-1 in RTL)
  KeyEventResult _controlRLByKeyboard(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _nextPage();
      return KeyEventResult.handled;
    } else if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _prevPage();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  int _lastWheelMs = 0;

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastWheelMs < 240) return;

      final double delta =
          event.scrollDelta.dy.abs() > event.scrollDelta.dx.abs()
              ? event.scrollDelta.dy
              : -event.scrollDelta.dx;

      if (delta.abs() > 12.0) {
        _lastWheelMs = now;
        if (delta > 0) {
          _nextPage();
        } else {
          _prevPage();
        }
      }
    }
  }

  @override
  void initState() {
    super.initState();
    final provider = MushafProvider.instance;
    _currentPage = _findInitialPage();
    _pageController = PageController(initialPage: _currentPage - 1);
    _isLoading = !provider.isReady;

    _spinnerController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1000),
    );

    final app = AppState.instance;
    // NOTE: _spinnerController is deliberately NOT in these merges. Each layer
    // has its own dedicated RepaintBoundary driven only by the state it paints:
    // underlay (highlights), static ink (base glyphs, headers, neutral rings),
    // and dynamic overlay (active audio rings, tooltips).
    _underlayRepaintListenable = Listenable.merge([
      _underlayRepaintTrigger,
      app.modeNotifier,
      app.blurModeNotifier,
    ]);
    _overlayRepaintListenable = Listenable.merge([
      _underlayRepaintTrigger,
      _overlayRepaintTrigger,
      app.hasClickedTajweedNotifier,
      _yellowWordsNotifier,
    ]);

    widget.controller.addListener(_onControllerProgress);
    widget.controller.activeAyah.addListener(_onActiveAyahChanged);
    app.currentMushafPage.addListener(_onExternalPageChanged);
    app.themeNotifier.addListener(_onVisualSettingsChanged);
    app.blurModeNotifier.addListener(_onVisualSettingsChanged);
    app.modeNotifier.addListener(_onVisualSettingsChanged);
    MaglisController.instance.sessionListenable
        .addListener(_onMaglisSessionChanged);
    AppModalRouteObserver.instance.activeModalsNotifier
        .addListener(_onModalStateChanged);

    MaglisController.instance.onSyncMushafUI = (page, surah, ayah) {
      if (!mounted) return;
      _navigationTargetAyah = (surah, ayah);
      if (QuranMetadata.isValidPage(page)) {
        if (page != _currentPage) {
          _goToPage(page);
        } else {
          _syncPageSelection(page);
        }
      }
    };

    if (provider.isReady) {
      _isLoading = false;
      _loadCurrentPage(_currentPage, notify: false);
    } else {
      _initMushafData();
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        AppState.instance.currentMushafPage.value = _currentPage;
        MushafProvider.instance.preloadAdjacentPages(
          _currentPage,
          MushafProvider.instance.lastViewportSize,
        );
        if (!AppState.instance.hasClickedMushafAudioAyah) {
          AppState.instance.showMushafAudioBanner();
        }
      }
    });
  }

  @override
  void didUpdateWidget(MushafView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerProgress);
      oldWidget.controller.activeAyah.removeListener(_onActiveAyahChanged);
      widget.controller.addListener(_onControllerProgress);
      widget.controller.activeAyah.addListener(_onActiveAyahChanged);
      _syncVisuals();
      _notifyUnderlayIfRelevant();
      _syncAudioOverlayState();
    }
    if (!oldWidget.isRecording && widget.isRecording) {
      final active = widget.controller.activeAyah.value;
      final int targetSurah = widget.controller.recitationCoordinate.$1;
      if (active == null ||
          !MushafView.isAyahOnPage(
            pageNumber: _currentPage,
            surah: targetSurah,
            ayah: active,
          )) {
        MushafView.ensureActiveAyahOnCurrentPage(
          controller: widget.controller,
          pageNumber: _currentPage,
        ).then((_) {
          if (mounted) {
            _syncVisuals();
          }
        });
      } else {
        _syncVisuals();
      }
      _notifyUnderlayIfRelevant();
    } else if (oldWidget.isRecording && !widget.isRecording) {
      _lastAdvancedSurah = null;
      _syncVisuals();
      _notifyUnderlayIfRelevant();
    } else if (!oldWidget.isRecording && widget.isRecording) {
      _notifyUnderlayIfRelevant();
    }
  }

  void _onModalStateChanged() {
    if (!mounted) return;
    if (!AppModalRouteObserver.instance.isModalOpen) {
      final ctrl = widget.controller;
      final (int activeSurah, int? activeAyah) = ctrl.recitationCoordinate;
      if (ctrl.isCoordinateSettled &&
          (activeSurah != _lastHandledSurah || activeAyah != _lastHandledAyah)) {
        _onActiveAyahChanged();
      }
      if (_needsSyncAfterModal) {
        _needsSyncAfterModal = false;
        _syncVisuals();
        _notifyUnderlayIfRelevant();
        _syncAudioOverlayState();
      }
    }
  }

  int _findInitialPage() {
    final coord = widget.controller.recitationCoordinate;
    return MushafProvider.instance.resolveInitialPage(
      surah: coord.$1,
      ayah: coord.$2,
    );
  }

  Future<void> _initMushafData() async {
    await MushafProvider.instance.loadData();
    if (mounted) {
      final initialPage = _findInitialPage();
      _currentPage = initialPage;
      AppState.instance.currentMushafPage.value = _currentPage;
      await _loadCurrentPage(_currentPage);
      if (_pageController.hasClients) {
        _pageController.jumpToPage(_currentPage - 1);
      } else {
        _pageController.dispose();
        _pageController = PageController(initialPage: _currentPage - 1);
      }
      setState(() => _isLoading = false);
    }
  }

  void _debouncedSavePosition(int pageNum, [int? surah, int? ayah]) {
    _savePositionDebounce?.cancel();
    _savePositionDebounce = Timer(const Duration(milliseconds: 400), () {
      if (!mounted || pageNum != _currentPage) return;
      AppState.instance.saveMushafPage(pageNum);
      if (surah != null && ayah != null) {
        AppState.instance.saveLastPosition(surah, ayah);
      }
    });
  }

  @override
  void dispose() {
    _clearPageVisuals(_currentPageObject);
    _spinnerController.dispose();
    _spinnerMark.dispose();
    _qvpViewCtrl.dispose();
    _pageController.dispose();
    _underlayRepaintTrigger.dispose();
    _staticRepaintTrigger.dispose();
    _overlayRepaintTrigger.dispose();
    _yellowWordsNotifier.dispose();
    AppModalRouteObserver.instance.activeModalsNotifier
        .removeListener(_onModalStateChanged);
    MaglisController.instance.sessionListenable
        .removeListener(_onMaglisSessionChanged);
    MaglisController.instance.onSyncMushafUI = null;
    _savePositionDebounce?.cancel();
    widget.controller.removeListener(_onControllerProgress);
    widget.controller.activeAyah.removeListener(_onActiveAyahChanged);
    final app = AppState.instance;
    app.currentMushafPage.removeListener(_onExternalPageChanged);
    app.themeNotifier.removeListener(_onVisualSettingsChanged);
    app.blurModeNotifier.removeListener(_onVisualSettingsChanged);
    app.modeNotifier.removeListener(_onVisualSettingsChanged);
    _focusNode.dispose();
    super.dispose();
  }

  bool _lastMaglisInSession = false;

  void _onMaglisSessionChanged() {
    final inSession = MaglisController.instance.inSession;
    if (_lastMaglisInSession != inSession) {
      _lastMaglisInSession = inSession;
      _requestSyncVisuals();
      if (mounted) setState(() {});
    }
  }

  Future<void> _advanceToNextSurah(int currentSurah) async {
    if (_isAdvancingSurah || !mounted || !widget.isRecording) return;
    final int nextSurah = currentSurah + 1;
    if (!QuranMetadata.isValidSurah(nextSurah)) return;

    _isAdvancingSurah = true;
    _lastAdvancedSurah = currentSurah;

    try {
      // Same base page-sync rule as every other coordinate move.
      _syncPageFollow(nextSurah, 1);

      await widget.controller.advanceToNextSurah(
        nextSurah: nextSurah,
        isRecording: widget.isRecording,
      );
      _requestSyncVisuals();
    } catch (e) {
      debugPrint('Error advancing to next surah: $e');
    } finally {
      await Future.delayed(const Duration(milliseconds: 300));
      _isAdvancingSurah = false;
    }
  }

  void _onControllerProgress() {
    final provider = MushafProvider.instance;
    final isCoveredOrTransitioning = AppModalRouteObserver.instance.isModalOpen;
    if (!mounted ||
        isCoveredOrTransitioning ||
        _isAdvancingSurah ||
        !provider.isReady) {
      return;
    }

    // NOTE: Page-turn sync is unified in _onActiveAyahChanged (_syncPageFollow).
    // Audio playback writes the same coordinate into the controller (activeAyah +
    // targetSurah — applyAudioProgress mirrors it), so it is followed by that one
    // rule like every other source. There is no audio-specific page branch here.

    final ctrl = widget.controller;
    final (int activeSurah, int? activeAyah) = ctrl.recitationCoordinate;

    // Follow settled coordinate if it changed (e.g. after surah retarget or manual selection)
    if (ctrl.isCoordinateSettled &&
        (activeSurah != _lastHandledSurah || activeAyah != _lastHandledAyah)) {
      _onActiveAyahChanged();
      return;
    }

    // One lead-word resolver for every source: audio cursor, peer's word, or
    // first unread while recording — decided by source priority inside it.
    final int? activeWord = ctrl.getLeadWordIndex(
      surah: activeSurah,
      ayah: activeAyah ?? 0,
      totalWords: 999,
      isRecording: widget.isRecording,
    );
    final int rev = ctrl.globalRevision.value;

    if (activeSurah == _lastProgressSurah &&
        activeAyah == _lastProgressAyah &&
        activeWord == _lastProgressWord &&
        rev == _lastProgressRev) {
      return;
    }
    _lastProgressSurah = activeSurah;
    _lastProgressAyah = activeAyah;
    _lastProgressWord = activeWord;
    _lastProgressRev = rev;

    // Visual synchronization (Unhide recited words live AND update yellow words for Tajweed tooltips)
    _syncVisuals();
    _notifyUnderlayIfRelevant(
      surah: activeSurah,
      ayah: activeAyah,
      lead: activeWord,
      rev: rev,
    );

    // Spinner start/stop and active audio overlay badge depend on audio state
    // transitions that don't always move the coordinate (buffering -> playing on same ayah).
    _checkSpinnerAnimation();
    _syncAudioOverlayState();

    if (!widget.isRecording) return;

    // 1. Hands-free recitation flow across Surahs (only when reciting the final ayah of the surah)
    final bool isOnLastAyahOfSurah = activeAyah != null &&
        QuranMetadata.isLastAyahInSurah(activeSurah, activeAyah);
    final bool isLastAyahOfSurahCompleted = isOnLastAyahOfSurah &&
        (ctrl.completedAyahsFor(activeSurah).contains(activeAyah) ||
            ctrl.isSurahFinished(activeSurah));

    if (isOnLastAyahOfSurah && isLastAyahOfSurahCompleted) {
      if (activeSurah < QuranMetadata.maxSurah &&
          _lastAdvancedSurah != activeSurah) {
        _advanceToNextSurah(activeSurah);
        return;
      }
    } else {
      if (_lastAdvancedSurah == activeSurah) {
        _lastAdvancedSurah = null;
      }
    }
  }

  void _onExternalPageChanged() {
    if (!mounted) return;
    final targetPage = AppState.instance.currentMushafPage.value;
    if (targetPage > 0 &&
        targetPage != _currentPage &&
        QuranMetadata.isValidPage(targetPage)) {
      _goToPage(targetPage);
    }
  }

  int? _lastHandledAyah;
  int? _lastHandledSurah;

  void _onActiveAyahChanged() {
    if (!mounted) return;

    // Do NOT process or record coordinate changes while the controller is retargeting.
    // Transient writes (null wipe, engine reset to 1) are merge noise.
    if (!widget.controller.isCoordinateSettled) {
      return;
    }

    final (int activeSurah, int? activeAyah) =
        widget.controller.recitationCoordinate;

    // Guard: skip all work if coord hasn't changed.
    // This prevents redundant FFI calls and word loops on every ASR phoneme tick.
    if (_lastHandledAyah == activeAyah && _lastHandledSurah == activeSurah) {
      return;
    }

    _lastHandledAyah = activeAyah;
    _lastHandledSurah = activeSurah;

    // Check spinner and overlay badge only when ayah coord actually changes (not every word tick).
    _checkSpinnerAnimation();
    _syncAudioOverlayState();

    // The one page-sync rule for every recitation source. Local ASR, audio
    // playback and Maglis packets all write the same coordinate into the
    // controller (activeAyah + targetSurah), so whenever that coordinate
    // changes, the mushaf follows it — through ayahs, pages and surahs — with
    // no per-source branch. A manual page turn never rewrites the coordinate:
    // the newest event wins, each event only applies once, as it is received.
    _syncPageFollow(activeSurah, activeAyah);

    _requestSyncVisuals();
    _notifyUnderlayIfRelevant();
  }

  /// Follows the controller's current coordinate to its page. This is the only
  /// place a source (audio playback, local ASR recitation, Maglis packets)
  /// moves the mushaf by itself: they all write (surah, ayah) into the
  /// controller, so the rule is source-agnostic.
  void _syncPageFollow(int surah, int? ayah) {
    // One base rule for every source: never chase the coordinate while the
    // controller is mid-merge — a surah retarget emits transient writes
    // (null wipe, engine reset to ayah 1) through the shared coordinate.
    // The merge's final write re-broadcasts the settled coordinate, which
    // re-triggers this method with the truth.
    if (!widget.controller.isCoordinateSettled) return;
    final provider = MushafProvider.instance;
    if (surah == 0 || ayah == null || !provider.isReady) return;
    if (provider.isAyahOnPage(
      pageNumber: _currentPage,
      surah: surah,
      ayah: ayah,
    )) {
      return;
    }
    final targetPage = provider.getPageForAyah(surah, ayah);
    if (targetPage == null || targetPage == _currentPage) return;
    _navigationTargetAyah = (surah, ayah);
    _goToPage(targetPage);
  }

  void _checkSpinnerAnimation() {
    final isBuffering = widget.controller.isAudioBuffering;
    final surah = widget.controller.audioSurah;
    final ayah = widget.controller.audioAyah;
    final page = _currentPageObject;

    final bool isBufferingOnThisPage = isBuffering &&
        surah != null &&
        ayah != null &&
        page != null &&
        !page.isDisposed &&
        MushafProvider.instance.isAyahOnPage(
          pageNumber: _currentPage,
          surah: surah,
          ayah: ayah,
        );

    if (isBufferingOnThisPage) {
      if (!_spinnerController.isAnimating) {
        _spinnerController.repeat();
      }
      _updateSpinnerMark(page, surah, ayah);
    } else {
      if (_spinnerController.isAnimating) {
        _spinnerController.stop();
      }
      _spinnerMark.value = null;
      _spinnerMarkKey = null;
    }
  }

  void _notifyUnderlayIfRelevant({
    int? surah,
    int? ayah,
    int? lead,
    int? rev,
  }) {
    final ctrl = widget.controller;
    final int s;
    final int? a;
    if (surah != null) {
      s = surah;
      a = ayah;
    } else {
      (s, a) = ctrl.recitationCoordinate;
    }
    final provider = MushafProvider.instance;
    final bool coordOnPage = s != 0 &&
        a != null &&
        provider.isReady &&
        provider.isAyahOnPage(pageNumber: _currentPage, surah: s, ayah: a);
    final int resolvedRev = rev ?? ctrl.globalRevision.value;
    final int? resolvedLead = coordOnPage
        ? (lead ??
            ctrl.getLeadWordIndex(
              surah: s,
              ayah: a,
              totalWords: 999,
              isRecording: widget.isRecording,
            ))
        : null;
    final nextState = (
      onPage: coordOnPage,
      surah: coordOnPage ? s : 0,
      ayah: coordOnPage ? a : null,
      lead: resolvedLead,
      rev: resolvedRev,
      recording: widget.isRecording,
    );
    final bool revChanged = resolvedRev != _lastUnderlayState?.rev;
    final bool wasOnPage = _lastUnderlayState?.onPage ?? false;
    if (_lastUnderlayState != nextState &&
        (coordOnPage || wasOnPage || revChanged)) {
      _lastUnderlayState = nextState;
      _underlayRepaintTrigger.value++;
    } else if (!coordOnPage && !wasOnPage && !revChanged) {
      _lastUnderlayState = nextState;
    }
  }

  void _syncAudioOverlayState() {
    final ctrl = widget.controller;
    final s = ctrl.audioSurah;
    final a = ctrl.audioAyah;
    final provider = MushafProvider.instance;
    final bool onThisPage = s != null &&
        a != null &&
        provider.isReady &&
        provider.isAyahOnPage(
          pageNumber: _currentPage,
          surah: s,
          ayah: a,
        );
    final nextState = (
      buffering: onThisPage && ctrl.isAudioBuffering,
      playing: onThisPage && ctrl.isAudioPlaying,
      surah: onThisPage ? s : null,
      ayah: onThisPage ? a : null,
    );
    if (_lastAudioOverlayState != nextState) {
      _lastAudioOverlayState = nextState;
      _overlayRepaintTrigger.value++;
    }
  }

  // Isolated buffering-spinner layer state: cached mark geometry plus the
  // key it was computed for, so word ticks during buffering hit an O(1)
  // identity guard instead of an FFI mark scan.
  //
  // The mark is a ValueNotifier, not a plain field: the presence/absence of
  // the arc layer must be reactive. A plain field clear happens with no
  // rebuild attached, so the arc widget would stay in the tree — frozen on
  // screen forever after buffering ends. The builder below reads the
  // geometry once per mark change; per-frame rotation stays on
  // _spinnerController.
  final ValueNotifier<({Offset center, double radius})?> _spinnerMark =
      ValueNotifier(null);
  ({int surah, int ayah, QvpPage page})? _spinnerMarkKey;

  /// Shared view controller for the single-page Qvp view. The page view's fit
  /// writes `view px = offsetX + scale · layout px` into it (page_view.dart's
  /// fit path); the buffering-spinner painter reads the same values at paint
  /// time, so the arc lands exactly on the ayah mark instead of in raw layout
  /// space — the fit transform is part of the page's geometry, not optional.
  final QvpViewController _qvpViewCtrl = QvpViewController();

  /// Caches the buffering ayah mark's geometry for the spinner layer: zero
  /// FFI and zero allocation per animation tick. The FFI mark scan runs only
  /// when the buffering ayah or page actually changes.
  void _updateSpinnerMark(QvpPage page, int surah, int ayah) {
    final key = (surah: surah, ayah: ayah, page: page);
    if (_spinnerMarkKey == key && _spinnerMark.value != null) return;
    _spinnerMarkKey = key;
    _spinnerMark.value = null;
    for (final m in page.ayahMarksView()) {
      if (widget.controller.isAyahAudioBuffering(m.surah, m.ayah)) {
        _spinnerMark.value = (center: Offset(m.cx, m.cy), radius: m.r * 0.80);
        return;
      }
    }
  }

  void _syncPageSelection(int pageNum) {
    final provider = MushafProvider.instance;
    if (_navigationTargetAyah != null) {
      final target = _navigationTargetAyah!;
      if (provider.isAyahOnPage(
        pageNumber: pageNum,
        surah: target.$1,
        ayah: target.$2,
      )) {
        _navigationTargetAyah = null;
        // The live coordinate can advance while a page transition settles.
        // Never retarget (which resets the ASR buffer) from a viewport callback
        // during recording; the newest recognition coordinate wins.
        if (!widget.isRecording && !widget.controller.isAudioActive) {
          if (widget.controller.activeAyah.value != target.$2 ||
              widget.controller.targetSurah != target.$1) {
            widget.controller.setManualAyah(target.$1, target.$2);
          }
        }
        return;
      }
    }

    // Manual page turn: the page never rewrites the recitation coordinate —
    // the coordinate belongs to the session (selection, ASR anchor, audio,
    // Maglis), the page is only the viewport. Swiping away leaves the anchor
    // in place: the active-ayah band and lead word stay bound to it, and the
    // moment the live source's next word lands, the newest event wins and
    // the view follows it. Clearing here used to orphan the anchor — after
    // swiping back, no coordinate existed to paint, and the highlight only
    // reappeared once the reciter's first word re-created it.

    // Preserve any existing selected ayah and save the page position.
    _debouncedSavePosition(pageNum);
  }

  void _stepPage(int dir) {
    final target = QuranMetadata.clampPage(_currentPage + dir);
    if (target == _currentPage) return;
    _savePositionDebounce?.cancel();
    _navigationTargetAyah = null;
    _goToPage(target);
  }

  void _nextPage() {
    _navigationTargetAyah = null;
    _stepPage(1);
  }

  void _prevPage() {
    _navigationTargetAyah = null;
    _stepPage(-1);
  }

  void _goToPage(int page, {bool animated = true}) {
    _savePositionDebounce?.cancel();
    final clamped = QuranMetadata.clampPage(page);
    if (clamped == _currentPage && _currentPageObject != null) return;

    // An earlier animation may complete after a newer coordinate has arrived.
    // Only the most recent navigation is allowed to settle the viewport.
    final navigationEpoch = ++_pageNavigationEpoch;
    _currentPage = clamped;
    if (AppState.instance.currentMushafPage.value != clamped) {
      AppState.instance.currentMushafPage.value = clamped;
    }
    MushafProvider.instance.preloadAdjacentPages(
      clamped,
      MushafProvider.instance.lastViewportSize,
    );

    if (_pageController.hasClients) {
      final targetIndex = clamped - 1;
      final currentIndex =
          _pageController.page?.round() ?? _pageController.initialPage;
      if (currentIndex != targetIndex) {
        _isProgrammaticScroll = true;
        final distance = (currentIndex - targetIndex).abs();
        final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
        if (animated && !reduceMotion && distance <= 2) {
          _pageController
              .animateToPage(
                targetIndex,
                duration: const Duration(milliseconds: 280),
                curve: Curves.easeOutCubic,
              )
              .whenComplete(() {
                if (mounted && navigationEpoch == _pageNavigationEpoch) {
                  _isProgrammaticScroll = false;
                  if (_currentPage == clamped) _settleOnPage(clamped);
                }
              });
          return;
        } else {
          _pageController.jumpToPage(targetIndex);
          _isProgrammaticScroll = false;
          _settleOnPage(clamped);
          return;
        }
      } else if (_isProgrammaticScroll) {
        // Rounding may report the new target while a previous animation is
        // still moving. Cancel that animation instead of letting it overshoot.
        _pageController.jumpToPage(targetIndex);
      }
    }
    _isProgrammaticScroll = false;
    _settleOnPage(clamped);
  }

  void _onPageChangedFromScroll(int index) {
    if (_isProgrammaticScroll) return;
    final targetPage = index + 1;
    if (targetPage == _currentPage) return;
    _currentPage = targetPage;
    if (AppState.instance.currentMushafPage.value != targetPage) {
      AppState.instance.currentMushafPage.value = targetPage;
    }
    MushafProvider.instance.preloadAdjacentPages(
      targetPage,
      MushafProvider.instance.lastViewportSize,
    );
  }

  void _settleOnPage(int pageNumber) {
    if (!mounted) return;
    _syncPageSelection(pageNumber);
    _loadCurrentPage(pageNumber);
    _debouncedSavePosition(pageNumber);
  }

  Future<void> _loadCurrentPage(
    int pageNumber, {
    QvpPage? oldPage,
    bool notify = true,
  }) async {
    final bool alreadyLoaded =
        MushafProvider.instance.getCachedPage(pageNumber) != null;
    var page = MushafProvider.instance.getCachedPage(pageNumber);
    if (page == null || page.isDisposed) {
      page = await MushafProvider.instance.getPage(pageNumber);
      if (!mounted || pageNumber != _currentPage) return;
    }
    _clearPageVisuals(oldPage ?? _currentPageObject);
    _currentPageObject = page;
    _lastUnderlayState = null;
    _lastAudioOverlayState = null;
    _checkSpinnerAnimation();
    _syncVisuals();
    _notifyUnderlayIfRelevant();
    _syncAudioOverlayState();

    if (notify && mounted && !alreadyLoaded) {
      setState(() {});
    }
  }

  void _clearPageVisuals(QvpPage? page) {
    if (page == null || page.isDisposed) return;
    if (_hasMasks) {
      page.unmask();
      _hasMasks = false;
    }
    _lastHiddenWords = const [];
    _spinnerMark.value = null;
    _spinnerMarkKey = null;
    if (_yellowWordsNotifier.value.isNotEmpty) {
      _yellowWordsNotifier.value = const [];
    }
  }

  // Visual synchronization & recitation highlights
  bool _needsSyncAfterModal = false;

  void _requestSyncVisuals() {
    if (!mounted) return;
    if (AppModalRouteObserver.instance.isModalOpen) {
      _needsSyncAfterModal = true;
      return;
    }
    _syncVisuals();
  }

  void _onVisualSettingsChanged() {
    _syncVisuals();
    _staticRepaintTrigger.value++;
    _underlayRepaintTrigger.value++;
    _overlayRepaintTrigger.value++;
    if (mounted) {
      setState(() {});
      MushafProvider.instance.preloadAdjacentPages(_currentPage);
    }
  }

  void _syncVisuals() {
    final page = _currentPageObject;
    if (page == null || page.isDisposed || !mounted) return;

    final app = AppState.instance;
    final ctrl = widget.controller;
    final bool isSessionActive =
        widget.isRecording || MaglisController.instance.inSession;
    final bool isBlurEffective =
        app.isBlurEffective(isRecording: isSessionActive);
    final bool needsTajweedTooltip =
        !app.hasClickedTajweedWord && app.currentMode == AppMode.tajweed;

    if (!isBlurEffective &&
        !needsTajweedTooltip &&
        !_hasMasks &&
        _yellowWordsNotifier.value.isEmpty) {
      return;
    }

    final int wordCount = page.words.length;
    final List<int> yellowWords = [];
    final List<int> hiddenWords = [];
    final Set<int> seenAyahsWithYellow = {};

    for (int i = 0; i < wordCount; i++) {
      final w = page.words[i];
      final int state =
          ctrl.getWordStatus(w.ayah, w.word - 1, surah: w.surah) ?? 0;

      if (needsTajweedTooltip && state == 2) {
        final ayahKey = QuranCoordinate.packAyahKey(w.surah, w.ayah);
        if (seenAyahsWithYellow.add(ayahKey)) {
          yellowWords.add(i);
        }
      } else if (isBlurEffective && state == 0) {
        hiddenWords.add(i);
      }
    }

    // Hifz Concealing masks (Native vector invisible ink)
    if (hiddenWords.isNotEmpty) {
      if (!listEquals(_lastHiddenWords, hiddenWords) || !_hasMasks) {
        page.mask(T.words(hiddenWords), 'hide');
        _hasMasks = true;
        _lastHiddenWords = List<int>.from(hiddenWords);
      }
    } else if (_hasMasks || _lastHiddenWords.isNotEmpty) {
      page.unmask();
      _hasMasks = false;
      _lastHiddenWords = const [];
    }

    // Notify Tajweed tooltips
    if (!listEquals(_yellowWordsNotifier.value, yellowWords)) {
      _yellowWordsNotifier.value = yellowWords;
    }
  }

  void _onWordTap(BuildContext context, QvpPage page, int wordIndex) {
    if (wordIndex < 0 || wordIndex >= page.words.length) return;
    int effectiveIndex = wordIndex;
    var w = page.words[effectiveIndex];
    var surah = w.surah;
    var ayah = w.ayah;
    var wordIndex0 = w.word - 1;

    bool isWordYellow(int a, int w0, int s) =>
        widget.controller.isWordYellow(a, w0, surah: s);

    // Proximity snap: if tapped adjacent to a yellow word on the same line, snap to it.
    if (!isWordYellow(ayah, wordIndex0, surah)) {
      if (effectiveIndex > 0 &&
          page.words[effectiveIndex - 1].line == w.line &&
          isWordYellow(
            page.words[effectiveIndex - 1].ayah,
            page.words[effectiveIndex - 1].word - 1,
            page.words[effectiveIndex - 1].surah,
          )) {
        effectiveIndex = effectiveIndex - 1;
        w = page.words[effectiveIndex];
        surah = w.surah;
        ayah = w.ayah;
        wordIndex0 = w.word - 1;
      } else if (effectiveIndex + 1 < page.words.length &&
          page.words[effectiveIndex + 1].line == w.line &&
          isWordYellow(
            page.words[effectiveIndex + 1].ayah,
            page.words[effectiveIndex + 1].word - 1,
            page.words[effectiveIndex + 1].surah,
          )) {
        effectiveIndex = effectiveIndex + 1;
        w = page.words[effectiveIndex];
        surah = w.surah;
        ayah = w.ayah;
        wordIndex0 = w.word - 1;
      }
    }

    QuranInteractionService.handleWordTap(
      context: context,
      surah: surah,
      ayah: ayah,
      wordIndex: wordIndex0,
      wordText: w.text,
      controller: widget.controller,
      isRecording: widget.isRecording,
      onAyahTap: _notifyUnderlayIfRelevant,
    );
  }

  void _onDecorationTap(QvpDecorationInfo dec) {
    if (dec.surah > 0 && dec.ayah > 0) {
      AppState.instance.markMushafAudioAyahClicked();
      QuranInteractionService.toggleAyahAudio(
        surah: dec.surah,
        ayah: dec.ayah,
        controller: widget.controller,
        isRecording: widget.isRecording,
      );
    }
  }

  void _paintStaticUnderlay(
      ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout) {
    if (page.isDisposed) return;
    MushafOverlays.paintSurahHeaders(
      canvas,
      page,
      layout,
      isDark: AppState.instance.isDarkMode,
      colors: AppState.instance.colors,
    );
  }

  void _paintUnderlay(
      ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout) {
    if (page.isDisposed) return;
    MushafOverlays.paintAyahHighlights(
      canvas,
      page,
      layout,
      controller: widget.controller,
      app: AppState.instance,
      isRecording: widget.isRecording,
    );
  }

  void _paintStaticOverlay(
      ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout) {
    if (page.isDisposed) return;
    final app = AppState.instance;
    final isDark = app.isDarkMode;
    final neutralRingColor = isDark
        ? const Color(0xFF94A3B8).withValues(alpha: 0.30)
        : const Color(0xFF64748B).withValues(alpha: 0.35);

    MushafOverlays.paintAyahMarks(
      canvas,
      page,
      layout,
      app: app,
      surfaceColor: MushafPalette.of(isDark).paper,
      goldColor: MushafPalette.of(isDark).gold,
      neutralRingColor: neutralRingColor,
      paintNeutral: true,
      paintActive: false,
    );
  }

  void _paintOverlay(
      ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout) {
    if (page.isDisposed) return;
    final app = AppState.instance;
    final c = app.colors;

    MushafOverlays.paintWordColorHighlights(
      canvas,
      page,
      layout,
      controller: widget.controller,
      app: app,
      isRecording: widget.isRecording,
    );

    MushafOverlays.paintAyahMarks(
      canvas,
      page,
      layout,
      app: app,
      surfaceColor: MushafPalette.of(app.isDarkMode).paper,
      goldColor: MushafPalette.of(app.isDarkMode).gold,
      controller: widget.controller,
      paintNeutral: false,
      paintActive: true,
    );

    if (!app.hasClickedTajweedWord &&
        app.currentMode == AppMode.tajweed &&
        _yellowWordsNotifier.value.isNotEmpty) {
      MushafOverlays.paintTajweedTooltip(
        canvas,
        size,
        page,
        layout,
        app: app,
        goldColor: c.gold,
        yellowWords: _yellowWordsNotifier.value,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final pal = MushafPalette.of(app.isDarkMode);

    if (_isLoading) {
      return _MushafBackdrop(
        palette: pal,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  color: pal.goldBright,
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'اتلو القرآن',
                style: TextStyle(
                  fontFamily: 'cairo',
                  fontSize: 19,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFFF2E7C9),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final padding = MediaQuery.paddingOf(context);
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final safeTop = math.max(padding.top, viewPadding.top);
    final safeBottom = math.max(padding.bottom, viewPadding.bottom);

    final double topPadding = safeTop + 10.0;
    final double bottomPadding = safeBottom + 96.0;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _controlRLByKeyboard,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final double usableHeight = math.max(
                0.0, constraints.maxHeight - topPadding - bottomPadding);
            final bool isWideScreen = constraints.maxWidth > 650;
            // The physical sheet: fills phones edge-to-edge (small desk
            // margin), and on desktop is a centered page of at most 800px
            // on the emerald desk — never a narrow column in a black void.
            final double pageContainerWidth = isWideScreen
                ? math.min(
                    math.min(constraints.maxWidth - 48.0, 800.0),
                    usableHeight * 0.74)
                : constraints.maxWidth - 16.0;

            final viewportSize = Size(pageContainerWidth, usableHeight);
            if (MushafProvider.instance.lastViewportSize != viewportSize) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  MushafProvider.instance.lastViewportSize = viewportSize;
                }
              });
            }

            return _MushafBackdrop(
              palette: pal,
              child: Listener(
                onPointerSignal: _onPointerSignal,
                child: Stack(
                  children: [
                    Padding(
                      padding: EdgeInsets.only(
                          top: topPadding, bottom: bottomPadding),
                      child: Center(
                        child: Container(
                          width: pageContainerWidth,
                          height: usableHeight,
                          decoration: BoxDecoration(
                            color: pal.paper,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: pal.gold.withValues(alpha: 0.55),
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.45),
                                blurRadius: 36,
                                offset: const Offset(0, 14),
                              ),
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.25),
                                blurRadius: 8,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: NotificationListener<ScrollNotification>(
                              onNotification: (notification) {
                                if (notification
                                    is ScrollStartNotification) {
                                  MushafProvider
                                      .instance.isPageScrolling.value = true;
                                } else if (notification
                                    is ScrollEndNotification) {
                                  _onScrollEnd();
                                } else if (notification
                                    is UserScrollNotification) {
                                  if (notification.direction ==
                                      ScrollDirection.idle) {
                                    _onScrollEnd();
                                  } else {
                                    MushafProvider
                                        .instance.isPageScrolling.value = true;
                                  }
                                }
                                return false;
                              },
                              child: PageView.builder(
                                controller: _pageController,
                                itemCount: QuranMetadata.maxPage,
                                padEnds: false,
                                physics: const ClampingScrollPhysics(),
                                onPageChanged: _onPageChangedFromScroll,
                                itemBuilder: (context, index) =>
                                    _buildPageItem(context, index + 1),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // Running heads + page medallion, bound to the sheet.
                    Positioned(
                      top: topPadding,
                      bottom: bottomPadding,
                      left: (constraints.maxWidth - pageContainerWidth) / 2,
                      width: pageContainerWidth,
                      child: IgnorePointer(
                        child: ValueListenableBuilder<int>(
                          valueListenable:
                              AppState.instance.currentMushafPage,
                          builder: (context, currentPage, _) {
                            final int page =
                                currentPage > 0 ? currentPage : _currentPage;
                            final int? surah = MushafProvider.instance
                                .getDominantSurahOnPage(page);
                            final String surahName = surah == null
                                ? ''
                                : QuranMetadata.getSurahNameArabic(surah);
                            final int juz = MushafPalette.juzForPage(page);
                            final headStyle = TextStyle(
                              fontFamily: 'cairo',
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: pal.inkSoft,
                              height: 1.0,
                            );
                            return Stack(
                              children: [
                                Positioned(
                                  top: 21,
                                  right: 26,
                                  child: Text(
                                    surahName.isEmpty
                                        ? ''
                                        : 'سورة $surahName',
                                    textScaler: TextScaler.noScaling,
                                    style: headStyle,
                                  ),
                                ),
                                Positioned(
                                  top: 21,
                                  left: 26,
                                  child: Text(
                                    'الجزء ${QuranTypography.toArabicDigits(juz)}',
                                    textScaler: TextScaler.noScaling,
                                    style: headStyle,
                                  ),
                                ),
                                if (widget.showBottomPageNumber)
                                  Positioned(
                                    bottom: 6,
                                    left: 0,
                                    right: 0,
                                    child: Center(
                                      child: Container(
                                        width: 34,
                                        height: 34,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: pal.paper,
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                              color: pal.gold, width: 1.4),
                                          boxShadow: [
                                            BoxShadow(
                                              color: pal.gold
                                                  .withValues(alpha: 0.35),
                                              blurRadius: 6,
                                              offset: const Offset(0, 2),
                                            ),
                                          ],
                                        ),
                                        child: Container(
                                          width: 27,
                                          height: 27,
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: pal.gold
                                                  .withValues(alpha: 0.55),
                                              width: 0.8,
                                            ),
                                          ),
                                          child: Text(
                                            QuranTypography.toArabicDigits(
                                                page),
                                            textDirection: TextDirection.rtl,
                                            textScaler: TextScaler.noScaling,
                                            style: TextStyle(
                                              fontFamily: 'cairo',
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w800,
                                              color: pal.ink,
                                              height: 1.0,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// Builds a single page item inside the horizontal train strip.
  Widget _buildPageItem(BuildContext context, int pageNum) {
    return _MushafPageItem(
      key: ValueKey<int>(pageNum),
      pageNum: pageNum,
      isCurrent: pageNum == _currentPage,
      viewCtrl: _qvpViewCtrl,
      onWordTap: (ctx, page, wordIdx) => _onWordTap(ctx, page, wordIdx),
      onDecorationTap: (dec) => _onDecorationTap(dec),
      staticUnderlay: _paintStaticUnderlay,
      underlay: _paintUnderlay,
      staticOverlay: _paintStaticOverlay,
      overlay: _paintOverlay,
      staticRepaintListenable: _staticRepaintTrigger,
      underlayRepaintListenable: _underlayRepaintListenable,
      overlayRepaintListenable: _overlayRepaintListenable,
      spinnerMark: _spinnerMark,
      spinnerController: _spinnerController,
    );
  }
}

/// Autonomous single-page host within the horizontal PageView.
///
/// Resolves and loads its own [QvpPage] independently from the parent view.
/// When the page decodes off-thread, this widget triggers its own local [setState],
/// eliminating race conditions, dropped rebuilds, and stuck blank white pages.
class _MushafPageItem extends StatefulWidget {
  final int pageNum;
  final bool isCurrent;
  final QvpViewController viewCtrl;
  final void Function(BuildContext context, QvpPage page, int wordIndex) onWordTap;
  final void Function(QvpDecorationInfo dec) onDecorationTap;
  final void Function(ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout)? staticUnderlay;
  final void Function(ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout)? underlay;
  final void Function(ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout)? staticOverlay;
  final void Function(ui.Canvas canvas, Size size, QvpPage page, QvpLayout? layout)? overlay;
  final Listenable? staticRepaintListenable;
  final Listenable? underlayRepaintListenable;
  final Listenable? overlayRepaintListenable;
  final ValueListenable<({Offset center, double radius})?> spinnerMark;
  final AnimationController spinnerController;

  const _MushafPageItem({
    super.key,
    required this.pageNum,
    required this.isCurrent,
    required this.viewCtrl,
    required this.onWordTap,
    required this.onDecorationTap,
    this.staticUnderlay,
    this.underlay,
    this.staticOverlay,
    this.overlay,
    this.staticRepaintListenable,
    this.underlayRepaintListenable,
    this.overlayRepaintListenable,
    required this.spinnerMark,
    required this.spinnerController,
  });

  @override
  State<_MushafPageItem> createState() => _MushafPageItemState();
}

class _MushafPageItemState extends State<_MushafPageItem> {
  QvpPage? _page;
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _resolvePage();
  }

  @override
  void didUpdateWidget(_MushafPageItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageNum != widget.pageNum) {
      _resolvePage();
    } else if (_page != null && _page!.isDisposed) {
      _resolvePage();
    }
  }

  void _resolvePage() {
    final cached = MushafProvider.instance.getCachedPage(widget.pageNum);
    if (cached != null && !cached.isDisposed) {
      _page = cached;
      _isLoading = false;
      return;
    }

    _isLoading = true;
    _page = null;
    MushafProvider.instance.getPage(widget.pageNum).then((p) {
      if (!mounted) return;
      if (p != null && !p.isDisposed) {
        setState(() {
          _page = p;
          _isLoading = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    var page = _page;
    if (page == null || page.isDisposed) {
      final cached = MushafProvider.instance.getCachedPage(widget.pageNum);
      if (cached != null && !cached.isDisposed) {
        page = cached;
        _page = cached;
        _isLoading = false;
      }
    }

    final c = AppState.instance.colors;
    if (page == null || page.isDisposed) {
      if (!_isLoading) {
        _resolvePage();
      }
      return ColoredBox(color: MushafPalette.of(AppState.instance.isDarkMode).paper);
    }

    return Stack(
      clipBehavior: Clip.hardEdge,
      children: [
        QvpPageView(
          page: page,
          controller: widget.isCurrent ? widget.viewCtrl : null,
          panZoomEnabled: false,
          selectionEnabled: false,
          layout: MushafProvider.mushafLayout,
          hitMaxDistance: 28.0,
          paper: MushafPalette.of(AppState.instance.isDarkMode).paper,
          paperShadow: false,
          defaultInk: MushafPalette.of(AppState.instance.isDarkMode).ink,
          onSwipe: null, // Critical: let outer PageView drive horizontal motion
          onWordTap: (word, _) => widget.onWordTap(context, page!, word.index),
          onDecorationTap: (dec, _) => widget.onDecorationTap(dec),
          staticUnderlay: widget.staticUnderlay,
          underlay: widget.underlay,
          staticOverlay: widget.staticOverlay,
          overlay: widget.overlay,
          staticRepaintListenable: widget.staticRepaintListenable,
          underlayRepaintListenable: widget.underlayRepaintListenable,
          overlayRepaintListenable: widget.overlayRepaintListenable,
        ),
        if (widget.isCurrent)
          ValueListenableBuilder<({Offset center, double radius})?>(
            valueListenable: widget.spinnerMark,
            builder: (context, spinnerMark, _) => spinnerMark == null
                ? const SizedBox.shrink()
                : Positioned.fill(
                    child: IgnorePointer(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _BufferingSpinnerPainter(
                            spinner: widget.spinnerController,
                            viewCtrl: widget.viewCtrl,
                            center: spinnerMark.center,
                            ringRadius: spinnerMark.radius,
                            color: c.primary,
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        const _MushafPageFrame(),
        const _PageGutterShadow(isLeftEdge: true),
        const _PageGutterShadow(isLeftEdge: false),
      ],
    );
  }
}

/// Isolated buffering-spinner layer: paints ONLY the rotating arc, at the
/// cached mark geometry, in the same layout coordinate space the page's
/// overlay painters use. Repaint is driven by the spinner controller alone,
/// so its ticks cost one tiny arc draw instead of a full page re-record.
class _BufferingSpinnerPainter extends CustomPainter {
  _BufferingSpinnerPainter({
    required AnimationController spinner,
    required QvpViewController viewCtrl,
    required this.center,
    required this.ringRadius,
    required this.color,
  }) : _spinner = spinner,
       _viewCtrl = viewCtrl,
       super(repaint: spinner);

  final AnimationController _spinner;

  /// The page view's live fit transform (`view px = offset + scale · layout
  /// px`). Read at paint time, never cached: a viewport resize re-fits before
  /// the next spinner tick, so the arc stays glued to the ayah mark.
  final QvpViewController _viewCtrl;
  final Offset center;
  final double ringRadius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (ringRadius <= 0) return;
    final double scale = _viewCtrl.scale;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..color = color
      ..strokeWidth = math.max(ringRadius * scale * 0.18, 1.4);
    canvas.drawArc(
      Rect.fromCircle(
        center: Offset(
          _viewCtrl.offsetX + center.dx * scale,
          _viewCtrl.offsetY + center.dy * scale,
        ),
        radius: ringRadius * scale * 0.58,
      ),
      _spinner.value * 2 * math.pi,
      2.4,
      false,
      paint,
    );
  }

  // Repaint comes from the controller listenable; painter identity changes
  // (new center/radius/color) rebuild the widget instead.
  @override
  bool shouldRepaint(_BufferingSpinnerPainter old) => false;
}

/// Subtle vertical gradient shadow along page edges mimicking physical paper depth (book gutter seam).
class _PageGutterShadow extends StatelessWidget {
  final bool isLeftEdge;
  const _PageGutterShadow({required this.isLeftEdge});

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 0,
      bottom: 0,
      left: isLeftEdge ? 0 : null,
      right: isLeftEdge ? null : 0,
      width: 14.0,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: isLeftEdge ? Alignment.centerLeft : Alignment.centerRight,
              end: isLeftEdge ? Alignment.centerRight : Alignment.centerLeft,
              colors: [
                Colors.black.withValues(alpha: 0.07),
                Colors.black.withValues(alpha: 0.02),
                Colors.transparent,
              ],
            ),
          ),
        ),
      ),
    );
  }
}


/// Decorative mushaf page frame: double hairline border with corner
/// diamonds, drawn above the page but fully pointer-transparent so word
/// taps and recitation highlights are untouched.
class _MushafPageFrame extends StatelessWidget {
  const _MushafPageFrame();

  @override
  Widget build(BuildContext context) {
    final pal = MushafPalette.of(AppState.instance.isDarkMode);
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomPaint(
          painter: _MushafPageFramePainter(
            gold: pal.gold,
            primary: pal.emerald,
          ),
        ),
      ),
    );
  }
}

class _MushafPageFramePainter extends CustomPainter {
  final Color gold;
  final Color primary;
  const _MushafPageFramePainter({required this.gold, required this.primary});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 120 || size.height < 200) return;
    // Printed-mushaf border: a confident double rule — thick gold outer,
    // fine emerald inner — with corner diamonds. Not hairlines on black.
    final outer = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..color = gold.withValues(alpha: 0.90);
    final mid = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..color = gold.withValues(alpha: 0.65);
    final inner = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..color = primary.withValues(alpha: 0.55);
    canvas.drawRect(
        Rect.fromLTWH(9, 9, size.width - 18, size.height - 18), outer);
    canvas.drawRect(
        Rect.fromLTWH(14, 14, size.width - 28, size.height - 28), mid);
    canvas.drawRect(
        Rect.fromLTWH(18, 18, size.width - 36, size.height - 36), inner);

    // Corner ornaments: filled gold diamond in an emerald ring.
    for (final corner in [
      const Offset(9, 9),
      Offset(size.width - 9, 9),
      Offset(9, size.height - 9),
      Offset(size.width - 9, size.height - 9),
    ]) {
      canvas.drawCircle(
          corner, 6.5, Paint()..color = primary.withValues(alpha: 0.90));
      final d = 4.6;
      final path = Path()
        ..moveTo(corner.dx, corner.dy - d)
        ..lineTo(corner.dx + d, corner.dy)
        ..lineTo(corner.dx, corner.dy + d)
        ..lineTo(corner.dx - d, corner.dy)
        ..close();
      canvas.drawPath(path, Paint()..color = gold);
    }

    // Small diamonds centered on each edge, like a bound page marker.
    for (final midPoint in [
      Offset(size.width / 2, 9),
      Offset(size.width / 2, size.height - 9),
    ]) {
      final d = 4.0;
      final path = Path()
        ..moveTo(midPoint.dx, midPoint.dy - d)
        ..lineTo(midPoint.dx + d, midPoint.dy)
        ..lineTo(midPoint.dx, midPoint.dy + d)
        ..lineTo(midPoint.dx - d, midPoint.dy)
        ..close();
      canvas.drawPath(path, Paint()..color = gold);
    }
  }

  @override
  bool shouldRepaint(_MushafPageFramePainter old) =>
      old.gold != gold || old.primary != primary;
}


/// The desk the mushaf rests on: deep emerald gradient with a faint
/// eight-point-star lattice, so desktop margins read as a reading desk,
/// never empty black.
class _MushafBackdrop extends StatelessWidget {
  final MushafPalette palette;
  final Widget child;
  const _MushafBackdrop({required this.palette, required this.child});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [palette.backdropTop, palette.backdropBottom],
        ),
      ),
      child: CustomPaint(
        painter: _BackdropLatticePainter(
          color: palette.goldBright.withValues(alpha: 0.055),
        ),
        child: child,
      ),
    );
  }
}

class _BackdropLatticePainter extends CustomPainter {
  final Color color;
  const _BackdropLatticePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = color;
    const step = 72.0;
    const r = 20.0;
    for (var y = step / 2; y < size.height + step; y += step) {
      for (var x = step / 2; x < size.width + step; x += step) {
        // Eight-point star: two overlapping squares, one rotated 45°.
        canvas.drawRect(
            Rect.fromCenter(center: Offset(x, y), width: r * 1.5, height: r * 1.5),
            paint);
        final d = r * 1.06;
        final path = Path()
          ..moveTo(x, y - d)
          ..lineTo(x + d, y)
          ..lineTo(x, y + d)
          ..lineTo(x - d, y)
          ..close();
        canvas.drawPath(path, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_BackdropLatticePainter old) => old.color != color;
}
