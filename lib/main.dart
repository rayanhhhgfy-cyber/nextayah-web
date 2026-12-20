/// بسم الله الرحمن الرحيم
///
/// ReciteQuran — Real-time Quran recitation tracking app.
///
/// Architecture:
///   main.dart → _Orchestrator (manages engine + audio + controller)
///            → TrackingScreen (UI)
///
/// The _Orchestrator initializes:
///   1. Microphone permissions
///   2. Sherpa-ONNX ASR engine (in a background Isolate)
///   3. Quran metadata (quran.json)
///   4. HighlightingController (bridges ASR → UI)
///
/// Recording flow:
///   AudioProcessor captures mic → feeds chunks to Controller →
///   Controller sends to SherpaEngine (Isolate) → gets transcription →
///   matches words against expected Quran text → updates highlighting
library;

import 'dart:async';
import 'dart:convert';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';

import 'core/app_state.dart';
import 'core/word_voice_store.dart';
import 'core/speech_pause_detector.dart';
import 'core/highlighting_controller.dart';
import 'ui/tracking_screen.dart';
import 'mushaf/mushaf_view.dart';
import 'maglis/maglis_controller.dart';
import 'maglis/maglis_core.dart';
import 'core/maglis_link_service.dart';
import 'core/app_audio_processor.dart';
import 'core/platform_utils.dart';
import 'mushaf/web/mushaf_web_storage.dart'
    if (dart.library.js_interop) 'mushaf/web/mushaf_web_storage_web.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'audio/quran_audio_handler.dart';
import 'audio/quran_audio_service.dart';
import 'audio/quran_download_service.dart';
import 'ui/widgets/dialogs/dialog_service.dart';

void main() async {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();

      // Initialize Windows audio backend as in reference app (alquranalkareem / quran_library)
      if (PlatformCapabilities.usesMediaKitAudio) {
        try {
          JustAudioMediaKit.bufferSize = 2 * 1024 * 1024;
          JustAudioMediaKit.ensureInitialized(windows: true);
        } catch (_) {}
      }

      // Initialize audio session for standard media/recitation playback (STREAM_MUSIC)
      if (PlatformCapabilities.isMobile) {
        try {
          final session = await AudioSession.instance;
          await session.configure(
            const AudioSessionConfiguration(
              avAudioSessionCategory: AVAudioSessionCategory.playback,
              avAudioSessionCategoryOptions:
                  AVAudioSessionCategoryOptions.duckOthers,
              avAudioSessionMode: AVAudioSessionMode.spokenAudio,
              androidAudioAttributes: AndroidAudioAttributes(
                contentType: AndroidAudioContentType.music,
                usage: AndroidAudioUsage.media,
              ),
              androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
            ),
          );
        } catch (e) {
          DebugLogger.logSimple(
            'AudioSession',
            'Failed to configure AudioSession: $e',
          );
        }
        unawaited(QuranAudioHandler.ensureInitialized());
      }

      unawaited(QuranDownloadService.instance.init());

      if (kReleaseMode) {
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) print(message);
        };
      }

      if (!PlatformCapabilities.isWeb) {
        // Transparent system bars for immersive experience
        SystemChrome.setSystemUIOverlayStyle(
          const SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
          ),
        );
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }

      await AppState.instance.load();
      runApp(const QuranApp());
    },
    (error, stack) {
      DebugLogger.logSimple('Error', 'Uncaught Error: $error');
    },
    zoneSpecification: ZoneSpecification(
      print: (Zone self, ZoneDelegate parent, Zone zone, String line) {
        if (!kReleaseMode || kIsWeb) {
          parent.print(zone, line);
        }
      },
    ),
  );
}

/// Root widget — rebuilds MaterialApp when theme/language changes.
class QuranApp extends StatelessWidget {
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  const QuranApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AppState.instance.themeNotifier,
      builder: (context, child) {
        final ThemeColors c = AppState.instance.colors;
        return MaterialApp(
          navigatorKey: QuranApp.navigatorKey,
          debugShowCheckedModeBanner: false,
          navigatorObservers: [AppModalRouteObserver.instance],
          title: 'Recite Quran - اتلو القران',
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.light, // v28 cream only
            scaffoldBackgroundColor: c.bg,
            colorScheme: ColorScheme(
              brightness: Brightness.light, // v28 cream only
              primary: c.primary,
              onPrimary: c.onPrimary,
              secondary: c.secondary,
              onSecondary: Colors.white,
              error: c.error,
              onError: Colors.white,
              surface: c.surface,
              onSurface: c.text,
              surfaceContainerHighest: c.surfaceHigh,
              outline: c.border,
            ),
            cardTheme: CardThemeData(
              color: c.surface,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(color: c.border, width: 1),
              ),
            ),
            dialogTheme: DialogThemeData(
              backgroundColor: c.surface,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: BorderSide(color: c.border, width: 1),
              ),
            ),
            fontFamily: 'cairo',
          ),
          builder: (context, child) {
            // Full-bleed on every screen: the mushaf sheet sizes itself
            // (max 800px on desktop) over its emerald desk backdrop.
            // The old 480px phone column on grey/black is gone.
            return child ?? const SizedBox.shrink();
          },
          home: const _Orchestrator(),
        );
      },
    );
  }
}

Map<String, dynamic> _decodePhonemeJsonBytes(Uint8List bytes) =>
    jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;

/// Offloads UTF-8 decoding and JSON parsing of the 12.8 MB phoneme dataset
/// to a background isolate on native platforms so the UI thread stays fluid.
class _IsolateQuranMetadataService extends QuranMetadataService {
  Map<String, dynamic>? _decodedJson;

  @override
  Map<String, dynamic>? get rawJson => _decodedJson ?? super.rawJson;

  @override
  String? get datasetRiwayah {
    final r = rawJson;
    final moshaf = r?['moshaf'];
    final v = (moshaf is Map ? moshaf['rewaya'] : null) ??
        r?['riwayah'] ??
        r?['rewaya'];
    return v?.toString().toLowerCase();
  }

  @override
  Future<void> loadData() async {
    if (rawJson != null) return;
    if (kIsWeb) {
      await super.loadData();
      return;
    }

    ByteData data;
    try {
      data = await rootBundle.load(
        'packages/recite_quran/assets/model/ordered_quran_phonemes.json',
      );
    } catch (_) {
      data = await rootBundle.load('assets/model/ordered_quran_phonemes.json');
    }
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    _decodedJson = await compute(_decodePhonemeJsonBytes, bytes);
  }
}

/// The conductor — owns the ASR engine, audio processor, and controller.
/// Manages the full lifecycle of a recording session.
class _Orchestrator extends StatefulWidget {
  const _Orchestrator();
  @override
  State<_Orchestrator> createState() => _OrchestratorState();
}

class _OrchestratorState extends State<_Orchestrator>
    with WidgetsBindingObserver {
  final SherpaEngine _engine = SherpaEngine();
  final AppAudioProcessor _audio = AppAudioProcessor();
  final SpeechPauseDetector _pauseDetector = SpeechPauseDetector();
  late final VoiceSearchController _voiceSearchCtrl;
  late final VoiceSearchController _liveSearchCtrl;
  bool _liveSearchBusy = false;
  bool _liveRetargeting = false;
  int _liveSessionEpoch = 0;
  int _lastLiveSearchMs = 0;
  int _lastLiveJumpMs = 0;
  String _lastLiveText = '';
  (int, int)? _liveCandidate;
  int _liveCandidateCount = 0;

  QuranRepository? _repo;
  HighlightingController? _ctrl;

  bool _isInit = true;
  bool _isRecording = false;
  // Watchdog auto-recovery (v31): if audio chunks keep flowing with
  // speech level but no transcription tokens arrive, the recognizer
  // has glitched — reset its session automatically instead of
  // forcing the reader to toggle listening off/on.
  Timer? _watchdogTimer;
  int _lastChunkMs = 0;
  int _lastTokenMs = 0;
  int _lastSpeechMs = 0;
  String _lastWatchdogText = '';
  int _watchdogRecoveries = 0;
  String _initStatus = 'Starting…';
  bool _isToggling = false; // Prevents double-tap hardware crashes
  bool _isMicStarting = false;
  bool _isMicCancelRequested = false;
  bool _warnedModelStorage = false;
  bool _isEngineLoading =
      false; // Tracks if ASR is compiling/extracting when user presses record
  bool _isVoiceSearching = false;
  bool _isVoiceSearchPaused = false;
  final ValueNotifier<String> _voiceSearchAsrNotifier = ValueNotifier('');
  String get _voiceSearchAsrText => _voiceSearchAsrNotifier.value;
  StreamSubscription? _transcriptionSub;
  bool _isBackgrounded = false;
  bool _maglisPausedAutoMuted = false;
  Timer? _maglisIdleTimer;
  Timer? _enginePrewarmTimer;
  int _prewarmEpoch = 0;
  DateTime? _maglisSoloSince;
  bool _hasAttachedMaglisBroadcast = false;

  /// Experimental conservative discovery on the existing ASR stream. Search
  /// does not open a microphone or reset the engine. Uncertain phrases do not
  /// move the viewport. This is not a calibrated correctness judgment.
  void _considerLiveSurah(String text, int streamEpoch) {
    if (_liveSearchBusy || _liveRetargeting || _ctrl == null ||
        _ctrl!.isAudioActive || MaglisController.instance.inSession ||
        streamEpoch != _engine.currentStreamEpoch) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastLiveSearchMs < 500 || now - _lastLiveJumpMs < 5000) return;
    final sample = text.length > 70 ? text.substring(text.length - 70) : text;
    if (sample == _lastLiveText || sample.length < 10) return;
    _lastLiveText = sample;
    _lastLiveSearchMs = now;
    _liveSearchBusy = true;
    final session = _liveSessionEpoch;
    unawaited(() async {
      try {
        await _liveSearchCtrl.preloadIndex();
        if (!_isRecording || session != _liveSessionEpoch) return;
        final match = await _liveSearchCtrl.processRealtime(sample, minLength: 8);
        if (!mounted || !_isRecording || session != _liveSessionEpoch ||
            !AppState.instance.liveSurahFollowNotifier.value ||
            streamEpoch != _engine.currentStreamEpoch || _ctrl == null ||
            _ctrl!.isAudioActive || MaglisController.instance.inSession) return;
        if (match == null || !match.isUnique || match.score < 0.90) {
          _liveCandidate = null;
          _liveCandidateCount = 0;
          return;
        }
        final candidate = (match.surah, match.ayah);
        if (candidate == _liveCandidate) {
          _liveCandidateCount++;
        } else {
          _liveCandidate = candidate;
          _liveCandidateCount = 1;
        }
        final current = _ctrl!.recitationCoordinate;
        // Within a Surah the existing sequential aligner owns progression and
        // repetition; avoid fighting it with stale cross-Quran search results.
        if (_liveCandidateCount < 2 || match.surah == current.$1) return;
        _liveRetargeting = true;
        final moved = await _ctrl!.reanchorLive(match.surah, match.ayah,
          wordOffset: match.endWordIdx + 1,
          stillActive: () => mounted && _isRecording &&
              session == _liveSessionEpoch &&
              AppState.instance.liveSurahFollowNotifier.value &&
              streamEpoch == _engine.currentStreamEpoch);
        if (moved) {
          DebugLogger.logSimple('LIVE_FOLLOW', 'Following Surah ${match.surah}, Ayah ${match.ayah}');
          _lastLiveJumpMs = DateTime.now().millisecondsSinceEpoch;
          _liveCandidate = null;
          _liveCandidateCount = 0;
        }
      } catch (error) {
        DebugLogger.logSimple('LIVE_FOLLOW', 'Search unavailable: $error');
      } finally {
        _liveSearchBusy = false;
        _liveRetargeting = false;
      }
    }());
  }

  void _cancelEnginePrewarm() {
    _prewarmEpoch++;
    _enginePrewarmTimer?.cancel();
    _enginePrewarmTimer = null;
  }

  void _syncMaglisBroadcastListeners() {
    final inSession = MaglisController.instance.inSession;
    if (inSession && !_hasAttachedMaglisBroadcast && _ctrl != null) {
      _hasAttachedMaglisBroadcast = true;
      _ctrl!.addListener(_throttledBroadcastMaglisProgress);
      _ctrl!.globalRevision.addListener(_throttledBroadcastMaglisProgress);
      _ctrl!.activeAyah.addListener(_throttledBroadcastMaglisProgress);
    } else if (!inSession && _hasAttachedMaglisBroadcast) {
      _hasAttachedMaglisBroadcast = false;
      _maglisBroadcastThrottle?.cancel();
      _ctrl?.removeListener(_throttledBroadcastMaglisProgress);
      _ctrl?.globalRevision.removeListener(_throttledBroadcastMaglisProgress);
      _ctrl?.activeAyah.removeListener(_throttledBroadcastMaglisProgress);
    }
  }

  // Timer logic removed, we now rely on Sherpa's VAD endpoint with 4s silence

  @override
  void initState() {
    super.initState();
    MaglisLinkService.instance.init();
    initModelDownloadTracker();
    WidgetsBinding.instance.addObserver(this);
    _voiceSearchCtrl = VoiceSearchController(engine: _engine);
    _liveSearchCtrl = VoiceSearchController(engine: _engine);
    QuranAudioService.instance.onAudioProgress = ({
      int? surah,
      int? ayah,
      int? wordIndex,
      required bool isPlaying,
      required bool isBuffering,
      bool? isPaused,
    }) {
      _ctrl?.applyAudioProgress(
        surah: surah,
        ayah: ayah,
        wordIndex: wordIndex,
        isPlaying: isPlaying,
        isBuffering: isBuffering,
        isPaused: isPaused,
      );
      AppState.instance.updateAudioState(
        surah: surah,
        ayah: ayah,
        wordIndex: wordIndex,
        isPlaying: isPlaying,
        isBuffering: isBuffering,
      );
    };
    QuranAudioService.instance.onPlayingChanged = _onVerseAudioPlayingChanged;
    MaglisController.instance.sessionListenable
        .addListener(_onMaglisSessionChangedForIdleTimer);
    MaglisController.instance.sessionListenable
        .addListener(_syncMaglisBroadcastListeners);

    MaglisController.instance.onGetSnapshotCumulativeMap = () {
      return _ctrl?.highlightStore.buildSnapshotMap() ?? {};
    };

    MaglisController.instance.onRemoteRecitationProgress = ({
      required int surah,
      required int ayah,
      int? activeWord,
      List<int> greenWords = const [],
      List<int> yellowWords = const [],
      List<int> redWords = const [],
      Map<int, List<ReciterError>>? errors,
      Map<String, int>? cumulative,
      bool isReciting = true,
    }) {
      if (mounted && _ctrl != null) {
        _ctrl!.applyRemoteRecitation(
          surah: surah,
          ayah: ayah,
          activeWord: activeWord,
          greenWords: greenWords,
          yellowWords: yellowWords,
          redWords: redWords,
          errors: errors,
          cumulative: cumulative,
          isReciting: isReciting,
        );
      }
    };

    MaglisController.instance.onRemoteFloorClaimed = (surah, ayah) {
      if (mounted && _ctrl != null) {
        _ctrl!.setManualAyah(surah, ayah);
        _ctrl!.clearHighlightsForwardFrom(surah, ayah);
        _ctrl!.globalRevision.value++;
        _stopRecordingForRemoteClaim();
      }
    };

    MaglisController.instance.onBeforeSessionDisposed = () async {
      if (!mounted) return;
      if (_isVoiceSearching) {
        await _stopVoiceSearch();
      }
      if (_isRecording) {
        _isRecording = false;
        _isToggling = false;
        _maglisBroadcastThrottle?.cancel();
        await _audio.stop();
        _engine.resetBuffer();
        _ctrl?.finalize();
        if (mounted) {
          setState(() {});
        }
      }
    };
    MaglisController.instance.onSessionEnded = () {
      _maglisPausedAutoMuted = false;
      AppState.instance.exitMaglisSession();
      if (mounted && _isRecording) {
        _stopRecordingForRemoteClaim();
      }
    };

    // Global subscription for Voice Search text and Endpoint auto-stopping
    _transcriptionSub = _engine.transcriptionStream.listen((res) {
      if (res.text != _lastWatchdogText) {
        _lastWatchdogText = res.text;
        _lastTokenMs = DateTime.now().millisecondsSinceEpoch;
      }
      if (_isRecording && !_isVoiceSearching &&
          AppState.instance.liveSurahFollowNotifier.value) {
        _considerLiveSurah(res.text, res.streamEpoch);
      }
      if (_isVoiceSearching && !_isVoiceSearchPaused && mounted) {
        _voiceSearchAsrNotifier.value = res.text;

        // REAL-TIME SEARCH EVALUATION
        _voiceSearchCtrl.processRealtime(res.text).then((rtResult) {
          if (rtResult != null) {
            // Unique match found! Instantly navigate to it without waiting.
            _stopVoiceSearch(precalculatedResult: rtResult);
          } else if (res.isFinal && _isVoiceSearching) {
            final current = _voiceSearchCtrl.currentResult.value;
            // Only auto-stop on silence endpoint if NO candidates were found at all.
            // When candidates exist, VoiceSearchDialog handles the user selection,
            // the dynamic countdown, and the Hold/Pause state.
            if (current == null || !current.hasCandidates) {
              DebugLogger.log(
                'VoiceSearch',
                'Auto-stopping on VAD endpoint (no matches found)',
              );
              _stopVoiceSearch();
            }
          }
        });
      }
    });

    _init();
    // Defer update check by 5s so Play Core native code doesn't compete
    // with XNNPACK/ONNX initialization for memory and IPC resources
    // during the critical startup window.
    Future.delayed(const Duration(seconds: 15), _checkForUpdates);

    if (PlatformCapabilities.supportsHighRefreshRate) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        try {
          await FlutterDisplayMode.setHighRefreshRate();
        } catch (e) {
          DebugLogger.logSimple(
            'DisplayMode',
            'Failed to set high refresh rate: $e',
          );
        }
      });
    }
  }

  Future<void> _checkForUpdates() async {
    if (!PlatformCapabilities.isAndroid) return;
    try {
      const platform = MethodChannel('com.recitequran.app/playstore');
      final bool hasPlayStore =
          await platform.invokeMethod('isPlayStoreInstalled');

      if (!hasPlayStore) {
        DebugLogger.logSimple('Update',
            'Play Store missing (LineageOS). Bypassing Play Core API.');
        return;
      }

      final info = await InAppUpdate.checkForUpdate();
      if (info.updateAvailability == UpdateAvailability.updateAvailable) {
        await InAppUpdate.performImmediateUpdate();
      }
    } catch (e) {
      DebugLogger.logSimple(
          'Update', "Play Core update check aborted safely: $e");
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      QuranAudioService.instance.stop();
      _cancelEnginePrewarm();
      _maglisIdleTimer?.cancel();
      _maglisIdleTimer = null;
      _maglisSoloSince = null;
      _maglisPausedAutoMuted = false;
      if (MaglisController.instance.inSession) {
        unawaited(MaglisController.instance.leaveSession());
      }
      return;
    }

    if (state == AppLifecycleState.resumed) {
      _isBackgrounded = false;
      _maglisIdleTimer?.cancel();
      _maglisIdleTimer = null;
      bool leftSoloTimeout = false;
      if (_maglisSoloSince != null) {
        final elapsed = DateTime.now().difference(_maglisSoloSince!);
        if (elapsed >= const Duration(minutes: 10) &&
            MaglisController.instance.inSession &&
            MaglisController.instance.participantCount <= 1) {
          leftSoloTimeout = true;
          _maglisPausedAutoMuted = false;
          unawaited(MaglisController.instance.leaveSession());
        }
        _maglisSoloSince = null;
      }
      if (!_engine.isInitialized) {
        _scheduleEnginePrewarm();
      }
      if (!leftSoloTimeout && MaglisController.instance.inSession) {
        if (defaultTargetPlatform == TargetPlatform.android) {
          // Restore communication audio, pre-background mic state, and peer links
          // without killing the Maglis session while foreground service is disabled.
          final shouldUnmute = _maglisPausedAutoMuted;
          _maglisPausedAutoMuted = false;
          unawaited(_restoreMaglisOnResume(unmuteMic: shouldUnmute));
        } else {
          MaglisPlatform.setSpeaker(true);
        }
      } else {
        _maglisPausedAutoMuted = false;
      }
    }

    // On Desktop (Windows, macOS, Linux) and Web, alt-tab, tab switching, and loss of focus
    // must NEVER leave the Maglis session so users can multitask while talking/listening!
    final bool isDesktopOrWeb =
        PlatformCapabilities.isWeb || PlatformCapabilities.isDesktop;

    if (state == AppLifecycleState.paused) {
      _cancelEnginePrewarm();
      if (!isDesktopOrWeb) {
        _isBackgrounded = true;
        if (MaglisController.instance.inSession) {
          if (defaultTargetPlatform == TargetPlatform.android &&
              !MaglisController.instance.isMicMuted) {
            // Mute local mic in background without killing the Maglis session
            // while FOREGROUND_SERVICE_MICROPHONE is temporarily disabled.
            _maglisPausedAutoMuted = true;
            unawaited(MaglisController.instance.setMicMuted(true));
          }
          _onMaglisSessionChangedForIdleTimer();
        }
      }
    }
  }

  Future<void> _restoreMaglisOnResume({required bool unmuteMic}) async {
    if (!MaglisController.instance.inSession) return;
    try {
      await MaglisPlatform.initAudio();
      if (unmuteMic && MaglisController.instance.inSession) {
        await MaglisController.instance.setMicMuted(false);
      }
      if (MaglisController.instance.inSession) {
        await MaglisController.instance.retryConnections();
      }
    } catch (_) {}
  }

  void _onMaglisSessionChangedForIdleTimer() {
    if (!_isBackgrounded) return;
    if (MaglisController.instance.participantCount > 1) {
      // Someone joined while we are in background: cancel idle countdown!
      _maglisIdleTimer?.cancel();
      _maglisIdleTimer = null;
      _maglisSoloSince = null;
    } else if (MaglisController.instance.inSession &&
        _maglisIdleTimer == null) {
      // Alone in room while backgrounded: start fresh 10-minute countdown
      _maglisSoloSince = DateTime.now();
      _maglisIdleTimer = Timer(const Duration(minutes: 10), () {
        if (_isBackgrounded &&
            MaglisController.instance.inSession &&
            MaglisController.instance.participantCount <= 1) {
          unawaited(MaglisController.instance.leaveSession());
        }
      });
    }
  }

  @override
  void dispose() {
    _liveSessionEpoch++;
    _liveSearchCtrl.clear();
    MaglisLinkService.instance.dispose();
    MaglisController.instance.sessionListenable
        .removeListener(_onMaglisSessionChangedForIdleTimer);
    MaglisController.instance.sessionListenable
        .removeListener(_syncMaglisBroadcastListeners);
    _maglisIdleTimer?.cancel();
    _maglisIdleTimer = null;
    _maglisSoloSince = null;
    _cancelEnginePrewarm();
    if (MaglisController.instance.inSession) {
      unawaited(MaglisController.instance.leaveSession());
    }
    MaglisController.instance.onRemoteFloorClaimed = null;
    MaglisController.instance.onRemoteRecitationProgress = null;
    MaglisController.instance.onGetSnapshotCumulativeMap = null;
    MaglisController.instance.onBeforeSessionDisposed = null;
    MaglisController.instance.onSessionEnded = null;
    if (_hasAttachedMaglisBroadcast) {
      _hasAttachedMaglisBroadcast = false;
      _maglisBroadcastThrottle?.cancel();
      _ctrl?.removeListener(_throttledBroadcastMaglisProgress);
      _ctrl?.globalRevision.removeListener(_throttledBroadcastMaglisProgress);
      _ctrl?.activeAyah.removeListener(_throttledBroadcastMaglisProgress);
    }
    WidgetsBinding.instance.removeObserver(this);
    QuranAudioService.instance.onAudioProgress = null;
    QuranAudioService.instance.onPlayingChanged = null;
    QuranAudioService.instance.stop();
    _transcriptionSub?.cancel();
    _audio.dispose();
    _ctrl?.dispose();
    _voiceSearchAsrNotifier.dispose();
    super.dispose();
  }

  /// Sequential initialization pipeline in the background.
  /// Does not block the splash screen for the heavy model extraction.
  Future<void> _init() async {
    try {
      // ASR engine initialization is lazily deferred until the user initiates recitation
      // or voice search via _ensureEngineReady(), keeping silent reading cool, lean, and jank-free.
      if (mounted) setState(() => _initStatus = 'Loading Quran database…');
      // Start Mushaf preload before phoneme JSON loading so native extraction/atlas
      // load does not wait behind the 12.8 MB phoneme dataset.
      MushafView.preloadData();
      final service = _IsolateQuranMetadataService();
      _repo = QuranRepository(service);
      final initialSurah = AppState.instance.lastSurah;
      final initialAyah = AppState.instance.lastAyah;
      await _repo!.loadSurahAsync(initialSurah);
      _voiceSearchCtrl.repository = _repo;
      _liveSearchCtrl.repository = _repo;

      // Voice search phonetic index is lazily loaded on first voice search tap,
      // saving ~20MB RAM and preventing background isolate CPU churn during startup and silent reading.

      _ctrl = HighlightingController(
        engine: _engine,
        repository: _repo!,
        isTajweed: AppState.instance.currentMode == AppMode.tajweed,
        config: AppState.instance.trackerConfig,
        // onAyahChanged is called on explicit user actions (manual tap, session start).
        // Automatic ayah-advance uses flushAndResetForNextAyah() inside
        // HighlightingController itself — that handles the flush-before-reset pattern.
        // We only clear the audio processor's frame buffer here (which is a no-op anyway).
        onAyahChanged: () {
          // DO NOT call _audio.clearBuffer() here: in continuous recitation,
          // clearing the frame buffer discards up to 480ms of audio, causing
          // the model to drop the first 2 letters of the incoming ayah.
          // DO NOT call _engine.resetBuffer() here.
          // The correct reset path at ayah boundaries is flushAndResetForNextAyah()
          // which is triggered from _onIsolateWordMatched in HighlightingController.
          // Calling resetBuffer() here would wipe the live cache before the flush,
          // silently discarding the final word's right-context tail every ayah.
        },
      );
      _syncMaglisBroadcastListeners();
      await _ctrl!.setTargetSurah(initialSurah);
      _ctrl!.setManualAyah(initialSurah, initialAyah);

      if (mounted) setState(() => _isInit = false);
      MaglisLinkService.instance.isAppReady = true;

      // Platform-aware ASR pre-warming:
      if (PlatformCapabilities.isWeb) {
        // On Web, warm up silently ONLY if the ~72MB model is already cached in browser IndexedDB.
        // If not cached, we strictly wait until the user taps Record to request bandwidth consent.
        _engine.isModelCached().then((isCached) {
          if (isCached && mounted && !_engine.isInitialized) {
            unawaited(_engine.initialize().catchError((_) {}));
          }
        });
      } else {
        // On Native (Android, iOS, Windows, macOS), schedule deferred pre-warm after the UI settles.
        _scheduleEnginePrewarm();
      }

      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        if (MaglisLinkService.instance.hasPendingRoomCode) {
          MaglisLinkService.instance.consumePendingIfAny(context);
          return;
        }

        if (PlatformCapabilities.isWeb)
          return; // Zero intro / popup interruptions on Web
        final prefs = await SharedPreferences.getInstance();
        final hasChosenTheme = prefs.getBool('has_chosen_theme') ?? false;
        if (!hasChosenTheme && mounted) {
          await DialogService.showThemeSelection(
            context,
            onThemeSelected: () {
              prefs.setBool('has_chosen_theme', true);
              Navigator.of(context).pop();
            },
          );
          if (mounted) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
            await _checkAndShowAppGuide();
          }
        } else {
          await _checkAndShowAppGuide();
        }
      });
    } catch (e) {
      DebugLogger.logSimple('INIT', '❌ Error: $e');
      if (mounted) setState(() => _initStatus = 'Error: $e');
    }
  }

  Future<void> _checkAndShowAppGuide() async {
    final prefs = await SharedPreferences.getInstance();
    final hasSeen = prefs.getBool('has_seen_app_guide_v1') ?? false;
    if (!hasSeen && mounted) {
      DialogService.showAppGuide(context);
    }
  }

  /// Silently pre-warms the ASR neural engine in the background on native platforms
  /// only after Mushaf data is ready, preventing the 72.7 MB ONNX copy/init from
  /// contending with first-run extraction.
  void _scheduleEnginePrewarm() {
    if (PlatformCapabilities.isWeb || _engine.isInitialized) return;
    final int epoch = ++_prewarmEpoch;
    _enginePrewarmTimer?.cancel();
    _enginePrewarmTimer = null;
    unawaited(_waitAndArmEnginePrewarm(epoch));
  }

  Future<void> _waitAndArmEnginePrewarm(int epoch) async {
    if (AppState.instance.isMushafMode && !MushafProvider.instance.isReady) {
      await MushafProvider.instance.loadData();
    }
    if (!mounted ||
        _isBackgrounded ||
        _engine.isInitialized ||
        epoch != _prewarmEpoch) {
      return;
    }

    _enginePrewarmTimer = Timer(const Duration(milliseconds: 1500), () {
      _enginePrewarmTimer = null;
      if (!mounted ||
          _isBackgrounded ||
          _engine.isInitialized ||
          epoch != _prewarmEpoch) {
        return;
      }
      DebugLogger.logSimple('ASR', '⚡ Background pre-warming ASR engine...');
      unawaited(_engine.initialize().catchError((e) {
        DebugLogger.logSimple(
          'ASR',
          '⚠️ Background engine pre-warm safely handled error: $e',
        );
      }));
    });
  }

  /// Ensures the ASR engine is initialized.
  /// On Web, prompts for user bandwidth consent if the ~72MB model is not yet downloaded.
  Future<bool> _ensureEngineReady() async {
    _cancelEnginePrewarm();

    if (_engine.isInitialized) return true;

    if (PlatformCapabilities.isWeb) {
      final bool isCached = await _engine.isModelCached();
      if (!isCached && mounted) {
        final bool? proceed = await DialogService.showModelDownload(context);
        if (proceed != true) {
          return false;
        }
      }
    }

    if (!_engine.isInitialized) {
      if (mounted) setState(() => _isEngineLoading = true);
      AppState.instance.startModelDownload();
      try {
        await _engine.initialize();
        if (_engine.isInitialized) {
          AppState.instance.completeModelDownload();
        } else {
          AppState.instance.resetModelDownload();
        }
      } catch (e) {
        AppState.instance.resetModelDownload();
      } finally {
        if (mounted) setState(() => _isEngineLoading = false);
      }
    }
    if (PlatformCapabilities.isWeb && _engine.isInitialized && mounted &&
        !_warnedModelStorage && _engine.modelStorageStatus == 'failed') {
      _warnedModelStorage = true;
      final isAr = AppState.instance.isArabic;
      await showDialog<void>(context: context, builder: (dialogContext) => AlertDialog(
        title: Text(isAr ? 'تعذر حفظ النموذج على الجهاز' : 'Model could not be saved'),
        content: Text(isAr
          ? 'يمكنك استخدام النموذج الآن، لكن قد تحتاج إلى تنزيله مجدداً بعد إغلاق التطبيق. تحقق من مساحة التخزين وإعدادات المتصفح.'
          : 'You can use the model now, but it may need downloading again after closing the app. Check browser storage space and settings.'),
        actions: [TextButton(onPressed: () => Navigator.pop(dialogContext),
          child: Text(isAr ? 'حسناً' : 'OK'))],
      ));
    }
    if (!_engine.isInitialized && mounted) {
      AppState.instance.showBanner(const AppBannerInfo(
        id: 'model_unavailable',
        messageEn: 'The offline recitation model could not be loaded. Check the connection and try again.',
        messageAr: 'تعذر تحميل نموذج التلاوة المحلي. تحقق من الاتصال وحاول مرة أخرى.',
        icon: Icons.cloud_off_rounded,
        isWarning: true,
        customDuration: Duration(seconds: 8),
      ));
    }
    return _engine.isInitialized;
  }

  Future<bool> _ensureMicPermission(PermissionReason reason) async {
    if (!PlatformCapabilities.isMobile) {
      return true;
    }
    final status = await Permission.microphone.status;
    if (status.isGranted) return true;

    final request = await Permission.microphone.request();
    if (request.isGranted) return true;

    if (mounted) {
      DialogService.showPermission(context, reason: reason);
    }
    return false;
  }

  Future<void> _startAudioRecordingStream({bool Function()? shouldContinue}) => _audio.start(
        shouldContinue: shouldContinue,
        onInterrupted: _onMicrophoneInterrupted,
        onChunk: (chunk, isFinal) {
          // Do not feed audio until a recording has successfully started.
          if (QuranAudioService.instance.isPlaying || !_isRecording) return;
          _lastChunkMs = DateTime.now().millisecondsSinceEpoch;
          var peak = 0.0;
          for (final v in chunk) {
            final a = v.abs();
            if (a > peak) peak = a;
          }
          if (peak > 0.02) _lastSpeechMs = _lastChunkMs;
          WordVoiceStore.instance.addChunk(chunk);
          _ctrl?.feed(chunk, isFinal: isFinal);
          if (!AppState.instance.pauseReviewNotifier.value) {
            _pauseDetector.reset();
          } else if (_pauseDetector.add(chunk)) {
            final session = _liveSessionEpoch;
            // Let the final ASR result and alignment command queue first.
            Future<void>(() {
              if (mounted && _isRecording && session == _liveSessionEpoch &&
                  !QuranAudioService.instance.isPlaying) _ctrl?.reviewPause();
            });
          }
        },
      );

  void _beginMicrophoneRequest() {
    if (!mounted) return;
    setState(() {
      _isMicStarting = true;
      _isMicCancelRequested = false;
    });
    AppState.instance.showBanner(const AppBannerInfo(
      id: 'microphone_request',
      messageEn: 'Waiting for microphone access. Use the cancel button to abandon this request.',
      messageAr: 'في انتظار الوصول إلى الميكروفون. استخدم زر الإلغاء لترك الطلب.',
      icon: Icons.mic_none_rounded,
      customDuration: Duration(seconds: 8),
    ));
  }

  void _cancelMicrophoneRequest() {
    if (!_isMicStarting || _isMicCancelRequested) return;
    _liveSessionEpoch++;
    if (mounted) {
      setState(() {
        _isMicCancelRequested = true;
        _isVoiceSearching = false;
      });
      AppState.instance.showBanner(const AppBannerInfo(
        id: 'microphone_cancelled',
        messageEn: 'Request cancelled. Dismiss any browser permission prompt; access will be closed if it is granted.',
        messageAr: 'أُلغي الطلب. أغلق نافذة إذن المتصفح؛ سيُغلق الوصول إذا مُنح.',
        icon: Icons.mic_off_rounded,
        customDuration: Duration(seconds: 10),
      ));
    }
  }

  void _finishMicrophoneRequest() {
    if (!mounted || !_isMicStarting) return;
    setState(() {
      _isMicStarting = false;
      _isMicCancelRequested = false;
    });
  }

  void _onMicrophoneInterrupted() {
    // Invalidate an in-flight start as well as any follow result from it.
    _liveSessionEpoch++;
    final wasRecording = _isRecording;
    final wasSearching = _isVoiceSearching;
    if (mounted && (wasRecording || wasSearching)) {
      setState(() {
        _isRecording = false;
        _isVoiceSearching = false;
      });
    }
    _maglisBroadcastThrottle?.cancel();
    unawaited(_audio.stop().catchError((Object _) {}));
    _engine.resetBuffer();
    _ctrl?.finalize();
    if (wasSearching) _voiceSearchCtrl.clear();
    if (wasRecording && MaglisController.instance.inSession) {
      unawaited(MaglisController.instance.releaseFloor(
        page: AppState.instance.currentMushafPage.value,
        surah: _ctrl?.targetSurah ?? AppState.instance.lastSurah,
        ayah: _ctrl?.activeAyah.value ?? AppState.instance.lastAyah,
      ));
    }
    if (mounted) {
      AppState.instance.showBanner(const AppBannerInfo(
        id: 'microphone_interrupted',
        messageEn: 'Recording stopped because the microphone was interrupted. Check the device and start again.',
        messageAr: 'توقف التسجيل بسبب انقطاع الميكروفون. تحقق من الجهاز ثم ابدأ مجدداً.',
        icon: Icons.mic_off_rounded,
        isWarning: true,
        customDuration: Duration(seconds: 8),
      ));
    }
  }

  void _showMicrophoneStartError() {
    AppState.instance.showBanner(const AppBannerInfo(
      id: 'microphone_unavailable',
      messageEn: 'Microphone could not start. Check permission and device settings, then try again.',
      messageAr: 'تعذر تشغيل الميكروفون. تحقق من الإذن وإعدادات الجهاز ثم حاول مجدداً.',
      icon: Icons.mic_off_rounded,
      isWarning: true,
      customDuration: Duration(seconds: 8),
    ));
  }

  void _onVerseAudioPlayingChanged(bool isAudio) {
    if (_isRecording) {
      if (isAudio) {
        // While verse audio is playing on Android, release the hardware mic
        // so playback doesn't conflict with capture or get invalidated by Android OS.
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
          _audio.stop().catchError((_) {});
        }
      } else {
        // Verse audio has stopped:
        _audio.clearBuffer();
        _engine.resetBuffer();
        // On Android, seamlessly re-open the mic stream so recitation works immediately!
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
          _startAudioRecordingStream().catchError((Object error) {
            DebugLogger.logSimple('AUDIO', 'Microphone restart failed: $error');
            if (mounted) {
              setState(() => _isRecording = false);
              _ctrl?.finalize();
              _showMicrophoneStartError();
            }
          });
        }
      }
    }
  }

  /// Toggles recording on/off with hardware-safe locking.
  Future<void> _toggleRecord() async {
    if (_isToggling) {
      _cancelMicrophoneRequest();
      return;
    }
    _isToggling = true;
    _liveSessionEpoch++;
    _pauseDetector.reset();
    _liveSearchCtrl.clear();
    _liveCandidate = null;
    _liveCandidateCount = 0;
    _lastLiveText = '';
    _lastLiveJumpMs = 0;
    final sessionEpoch = _liveSessionEpoch;

    try {
      if (_isRecording) {
        _maglisBroadcastThrottle?.cancel();
        await _audio.stop();
        _engine.resetBuffer();
        _ctrl?.finalize();
        if (MaglisController.instance.inSession) {
          _broadcastMaglisProgress();
          unawaited(MaglisController.instance.releaseFloor(
            page: AppState.instance.currentMushafPage.value,
            surah: _ctrl?.targetSurah ?? AppState.instance.lastSurah,
            ayah: _ctrl?.activeAyah.value ?? AppState.instance.lastAyah,
          ));
          MaglisPlatform.setSpeaker(true);
        }
        // Screen remains awake continuously
        if (mounted) {
          setState(() {
            _isRecording = false;
          });
        }
      } else {
        if (!await _ensureMicPermission(PermissionReason.tracking)) {
          _isToggling = false;
          return;
        }

        // Ensure engine is ready
        if (!await _ensureEngineReady()) {
          _isToggling = false;
          return;
        }

        QuranAudioService.instance.stop();
        _engine.resetBuffer();

        if (_ctrl != null) {
          final int currentPage = AppState.instance.currentMushafPage.value;
          final int? activeAyah = _ctrl!.activeAyah.value;
          final int activeSurah = _ctrl!.targetSurah != 0
              ? _ctrl!.targetSurah
              : AppState.instance.lastSurah;

          int selectedSurah =
              QuranMetadata.isValidSurah(activeSurah) ? activeSurah : 1;
          int selectedAyah = (activeAyah != null && activeAyah > 0)
              ? activeAyah
              : AppState.instance.lastAyah;

          if (AppState.instance.isMushafMode) {
            // In a Maglis session, if another peer was reciting or an active verse was established,
            // maintain that exact verse instead of falling back to the first ayah on the page!
            final maglis = MaglisController.instance;
            if (maglis.inSession &&
                maglis.remoteAyah > 0 &&
                (maglis.isRemoteReciting || activeAyah == null) &&
                MushafProvider.instance.isAyahOnPage(
                  pageNumber: currentPage,
                  surah: maglis.remoteSurah,
                  ayah: maglis.remoteAyah,
                )) {
              selectedSurah = maglis.remoteSurah;
              selectedAyah = maglis.remoteAyah;
            } else if (activeAyah == null ||
                !MushafProvider.instance.isAyahOnPage(
                  pageNumber: currentPage,
                  surah: selectedSurah,
                  ayah: activeAyah,
                )) {
              final firstOnPage =
                  MushafProvider.instance.getFirstAyahOnPage(currentPage);
              if (firstOnPage != null) {
                selectedSurah = firstOnPage.$1;
                selectedAyah = firstOnPage.$2;
              } else {
                selectedAyah = 1;
              }
            } else {
              selectedAyah = activeAyah;
            }
          } else {
            // In Verse List mode:
            // Verses are chosen manually in the active surah. Do not reset to first ayah of Mushaf page!
            selectedSurah = QuranMetadata.isValidSurah(_ctrl!.targetSurah)
                ? _ctrl!.targetSurah
                : AppState.instance.lastSurah;
            selectedAyah = (activeAyah != null && activeAyah > 0)
                ? activeAyah
                : (AppState.instance.lastAyah > 0
                    ? AppState.instance.lastAyah
                    : 1);
          }

          if (_ctrl!.targetSurah != selectedSurah) {
            await _ctrl!.setTargetSurah(
              selectedSurah,
              preserveOtherSurahStates: true,
              clearTargetSurah: false,
            );
          }
          _ctrl!.setManualAyah(selectedSurah, selectedAyah);
          AppState.instance.saveLastPosition(selectedSurah, selectedAyah);
          final mappedPage = MushafProvider.instance
              .getPageForAyah(selectedSurah, selectedAyah);
          if (mappedPage != null) {
            AppState.instance.saveMushafPage(mappedPage);
          }

          // Wait for actual microphone acquisition before advertising a session,
          // starting the tracker or saving a history interval.
          _beginMicrophoneRequest();
          await _startAudioRecordingStream(
            shouldContinue: () => mounted && sessionEpoch == _liveSessionEpoch,
          );
          if (!mounted || sessionEpoch != _liveSessionEpoch) {
            await _audio.stop();
            return;
          }

          // Only clear highlighting when the reciter presses the record button:
          // The current verse and any verse coming after it clears its coloring/highlighting
          // so it can be recolored by the new record. Verses before are strictly preserved.
          _ctrl!.clearHighlightsForwardFrom(selectedSurah, selectedAyah);
          MaglisController.instance
              .clearHighlightsFrom(selectedSurah, selectedAyah);

          _lastProcessedAyah = null;
          _lastProcessedSurah = null;

          _ctrl!.globalRevision.value++;

          _ctrl!.setRemoteReciting(false);
          _ctrl!.startRecordingSession();
          if (MaglisController.instance.inSession) {
            unawaited(MaglisController.instance.claimFloor(
              page: mappedPage ?? currentPage,
              surah: selectedSurah,
              ayah: selectedAyah,
              activeWord: 0,
            ));
          }
          if (mounted) setState(() => _isRecording = true);
          _startWatchdog();
          _broadcastMaglisProgress();
        }
      }
    } catch (e) {
      DebugLogger.logSimple('RECORD', '❌ ERROR: $e');
      try { await _audio.stop(); } catch (_) {}
      _ctrl?.finalize();
      if (mounted) {
        setState(() => _isRecording = false);
        if (sessionEpoch == _liveSessionEpoch) _showMicrophoneStartError();
      }
    } finally {
      _finishMicrophoneRequest();
      _isToggling = false;
    }
  }

  void _startWatchdog() {
    _watchdogTimer?.cancel();
    final now = DateTime.now().millisecondsSinceEpoch;
    _lastChunkMs = now;
    _lastTokenMs = now;
    _lastSpeechMs = 0;
    _watchdogTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!mounted || !_isRecording || _isVoiceSearching) return;
      final t = DateTime.now().millisecondsSinceEpoch;
      final speechRecent = _lastSpeechMs > 0 && t - _lastSpeechMs < 3000;
      final tokensStalled = t - _lastTokenMs > 8000;
      final chunksStalled = t - _lastChunkMs > 5000;
      if ((speechRecent && tokensStalled) || chunksStalled) {
        _watchdogRecoveries++;
        DebugLogger.logSimple('WATCHDOG',
            'Recognizer stall (speech=$speechRecent tokensStalled=$tokensStalled chunksStalled=$chunksStalled) — auto-reset #$_watchdogRecoveries');
        _ctrl?.recoverRecognizerSession();
        _lastTokenMs = t;
        _lastChunkMs = t;
        _lastWatchdogText = '';
      }
    });
  }

  void _stopRecordingForRemoteClaim() {
    _liveSessionEpoch++;
    if (!_isRecording) return;
    _isRecording = false;
    _isToggling = false;
    _maglisBroadcastThrottle?.cancel();
    _audio.stop();
    _engine.resetBuffer();
    _ctrl?.finalize();
    // Screen remains awake continuously
    if (mounted) {
      setState(() {});
    }
    if (MaglisController.instance.inSession &&
        !MaglisController.instance.isLeaving) {
      MaglisPlatform.setSpeaker(true);
    }
    AppState.instance.showBanner(AppBannerInfo(
      id: 'maglis_reciter_changed',
      messageAr: 'انتقلت التلاوة للمشارك الآخر • استمع وتابع معه',
      messageEn: 'Recitation passed to peer • Listen and follow along',
      icon: Icons.record_voice_over_rounded,
      customDuration: const Duration(seconds: 3),
    ));
  }

  Timer? _maglisBroadcastThrottle;
  int? _lastProcessedAyah;
  int? _lastProcessedSurah;

  void _throttledBroadcastMaglisProgress() {
    if (!MaglisController.instance.isLocalReciting || !_isRecording) return;
    final int? currentAyah = _ctrl?.activeAyah.value;
    // When ayah transitions or finishes, broadcast immediately to flush completed words without throttle lag
    if (currentAyah != null && currentAyah != _lastProcessedAyah) {
      _maglisBroadcastThrottle?.cancel();
      _broadcastMaglisProgress();
      return;
    }
    if (_maglisBroadcastThrottle?.isActive ?? false) return;
    _maglisBroadcastThrottle = Timer(const Duration(milliseconds: 35), () {
      _broadcastMaglisProgress();
    });
  }

  void _broadcastMaglisProgress() {
    final maglis = MaglisController.instance;
    if (!maglis.isLocalReciting || !_isRecording || _ctrl == null) return;

    final int targetSurah = _ctrl!.targetSurah;
    final int? activeAyah = _ctrl!.activeAyah.value;
    if (activeAyah == null) return;

    final int currentPage = AppState.instance.currentMushafPage.value;
    final int page =
        MushafProvider.instance.getPageForAyah(targetSurah, activeAyah) ??
            currentPage;

    // If activeAyah just advanced, ensure the previous ayah's final word is flushed preserving exact errors
    if (_lastProcessedAyah != null &&
        (_lastProcessedAyah != activeAyah ||
            _lastProcessedSurah != targetSurah)) {
      final prevAyah = _lastProcessedAyah!;
      final prevSurah = _lastProcessedSurah!;
      final prevVerse = _ctrl!.repository.getVerse(prevSurah, prevAyah);
      final prevWordCount = prevVerse?.uthmaniWords.length ?? 0;
      final prevClassification = _ctrl!.extractAyahWordClassification(
        prevSurah,
        prevAyah,
        prevWordCount,
      );

      if (prevClassification.greenWords.isNotEmpty ||
          prevClassification.yellowWords.isNotEmpty ||
          prevClassification.redWords.isNotEmpty) {
        final prevPage =
            MushafProvider.instance.getPageForAyah(prevSurah, prevAyah) ?? page;
        maglis.broadcastRecitation(
          page: prevPage,
          surah: prevSurah,
          ayah: prevAyah,
          activeWord: null,
          greenWords: prevClassification.greenWords,
          yellowWords: prevClassification.yellowWords,
          redWords: prevClassification.redWords,
          errors: prevClassification.wordErrors,
        );
      }
    }
    _lastProcessedAyah = activeAyah;
    _lastProcessedSurah = targetSurah;

    // Scan canonical verse words directly from loaded repository (never depends on GPU page cache)
    final currentVerse = _ctrl!.repository.getVerse(targetSurah, activeAyah);
    final wordCount = currentVerse?.uthmaniWords.length ?? 0;

    final classification = _ctrl!.extractAyahWordClassification(
      targetSurah,
      activeAyah,
      wordCount,
    );

    final activeWord = _ctrl!.getLeadWordIndex(
      surah: targetSurah,
      ayah: activeAyah,
      totalWords: wordCount,
      isRecording: true,
    );

    maglis.broadcastRecitation(
      page: page,
      surah: targetSurah,
      ayah: activeAyah,
      activeWord: activeWord,
      greenWords: classification.greenWords,
      yellowWords: classification.yellowWords,
      redWords: classification.redWords,
      errors: classification.wordErrors,
    );
  }

  /// Toggles global voice search across the Quran
  Future<void> _toggleVoiceSearch() async {
    QuranAudioService.instance.stop();
    if (_isToggling) {
      _cancelMicrophoneRequest();
      return;
    }

    if (_isVoiceSearching) {
      await _stopVoiceSearch();
    } else {
      if (_isRecording) {
        await _toggleRecord();
      }
      await _startVoiceSearch();
    }
  }

  Future<void> _startVoiceSearch() async {
    QuranAudioService.instance.stop();
    if (_isVoiceSearching || _isToggling) return;
    _isToggling = true;
    final sessionEpoch = ++_liveSessionEpoch;

    try {
      if (!await _ensureMicPermission(PermissionReason.voiceSearch)) {
        _isToggling = false;
        return;
      }

      if (!await _ensureEngineReady()) {
        _isToggling = false;
        return;
      }

      // Suspend highlighting controller so it doesn't consume/reset the engine buffer!
      _ctrl?.finalize();

      // SHOW UI IMMEDIATELY!
      if (mounted) {
        setState(() {
          _isVoiceSearching = true;
        });
      }
      _voiceSearchAsrNotifier.value = '';

      await _voiceSearchCtrl.startSearch();

      _isVoiceSearchPaused = false;
      _beginMicrophoneRequest();
      await _audio.start(
        shouldContinue: () => mounted && sessionEpoch == _liveSessionEpoch,
        onInterrupted: _onMicrophoneInterrupted,
        onChunk: (chunk, isFinal) {
          if (_isVoiceSearching && !_isVoiceSearchPaused) {
            _engine.transcribe(chunk, isFinal: isFinal);
          }
        },
      );
      if (!mounted || sessionEpoch != _liveSessionEpoch) await _audio.stop();
    } catch (e) {
      DebugLogger.logSimple('VOICE_SEARCH', '❌ START ERROR: $e');
      try { await _audio.stop(); } catch (_) {}
      _voiceSearchCtrl.clear();
      if (mounted) {
        setState(() => _isVoiceSearching = false);
        if (sessionEpoch == _liveSessionEpoch) _showMicrophoneStartError();
      }
    } finally {
      _finishMicrophoneRequest();
      _isToggling = false;
    }
  }

  Future<void> _stopVoiceSearch({AnchorResult? precalculatedResult}) async {
    if (!_isVoiceSearching || _isToggling) return;
    _isToggling = true;
    _isVoiceSearchPaused = false;

    try {
      await _audio.stop();
      _engine.resetBuffer();
      // Screen remains awake continuously

      if (mounted) {
        setState(() {
          _isVoiceSearching = false;
        });
      }

      AnchorResult? result = precalculatedResult;
      if (result == null) {
        result = await _voiceSearchCtrl.stopSearch(_voiceSearchAsrText);
      }
      _voiceSearchCtrl.clear();
      if (result != null && _ctrl != null) {
        await _ctrl!.setTargetSurah(
          result.surah,
          preserveOtherSurahStates: true,
          clearTargetSurah: false,
        );
        _ctrl!.setManualAyah(result.surah, result.ayah);
        AppState.instance.saveLastPosition(result.surah, result.ayah);
        final mappedPage =
            MushafProvider.instance.getPageForAyah(result.surah, result.ayah);
        if (mappedPage != null) {
          AppState.instance.saveMushafPage(mappedPage);
        }
      } else {
        // Fallback: resume previous state if no Ayah was found
        _ctrl?.resumeTracking();

        AppState.instance.showAyahNotFoundBanner();
      }
    } catch (e) {
      DebugLogger.logSimple('VOICE_SEARCH', '❌ STOP ERROR: $e');
    } finally {
      _isToggling = false;
    }
  }

  void _onVoiceSearchHoldChanged(bool isPaused) {
    _isVoiceSearchPaused = isPaused;
    if (!isPaused) {
      _engine.resetBuffer();
      _audio.clearBuffer();
    }
  }

  /// Warm, elegant splash screen with Quran ayah.
  Widget _loadingScreen() {
    final ThemeColors c = AppState.instance.colors;
    if (kIsWeb) {
      return Scaffold(
        backgroundColor: c.bg,
        body: const SizedBox.expand(),
      );
    }
    return Scaffold(
      backgroundColor: c.bg,
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Spacer(flex: 3),

            // ── Decorative top line ──
            Container(
              width: 60,
              height: 1.5,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    Colors.transparent,
                    c.gold.withValues(alpha: 0.4),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),

            // ── Quran Ayah ──
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  'وَلَقَدْ يَسَّرْنَا الْقُرْآنَ لِلذِّكْرِ فَهَلْ مِن مُّدَّكِرٍ',
                  style: TextStyle(
                    color: c.text.withValues(alpha: 0.7),
                    fontSize: 24,
                  ),
                  textAlign: TextAlign.center,
                  textDirection: TextDirection.rtl,
                ),
              ),
            ),

            const SizedBox(height: 24),

            // ── Decorative bottom line ──
            Container(
              width: 60,
              height: 1.5,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    Colors.transparent,
                    c.gold.withValues(alpha: 0.4),
                    Colors.transparent,
                  ],
                ),
              ),
            ),

            const Spacer(flex: 2),

            // ── Loading indicator ──
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 1.5,
                valueColor: AlwaysStoppedAnimation(
                  c.gold.withValues(alpha: 0.5),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _initStatus,
              style: TextStyle(
                color: c.muted.withValues(alpha: 0.5),
                fontSize: 12,
              ),
            ),
            const Spacer(flex: 1),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isInit) return _loadingScreen();
    return TrackingScreen(
      controller: _ctrl!,
      isRecording: _isRecording,
      isLoadingEngine: _isEngineLoading,
      isMicStarting: _isMicStarting,
      isMicCancelRequested: _isMicCancelRequested,
      isVoiceSearching: _isVoiceSearching,
      voiceSearchText: _voiceSearchAsrText,
      voiceSearchTextNotifier: _voiceSearchAsrNotifier,
      voiceSearchController: _voiceSearchCtrl,
      onToggleRecord: _toggleRecord,
      onVoiceSearchToggle: _toggleVoiceSearch,
      isVoiceSearchLoading: _voiceSearchCtrl.isIndexLoading,
      onVoiceSearchHoldChanged: _onVoiceSearchHoldChanged,
      onSelectVoiceCandidate: (surah, ayah) {
        _stopVoiceSearch(
          precalculatedResult: AnchorResult(surah: surah, ayah: ayah),
        );
      },
      onClearBuffer: () {
        _engine.resetBuffer();
        _audio.clearBuffer();
      },
    );
  }
}
