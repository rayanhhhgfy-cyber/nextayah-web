import 'dart:async';
import 'package:flutter/foundation.dart';

import '../../data/quran_data.dart';
import '../../engine/asr_token_processor.dart';
import '../../engine/sherpa_engine.dart';
import '../tajweed/error_explainer.dart';
import 'phoneme_alignment_isolate.dart';
import 'surah_highlight_store.dart';

export '../../engine/asr_token_processor.dart';
export 'phoneme_alignment_isolate.dart';
export 'surah_highlight_store.dart';

// ═══════════════════════════════════════════════════════════════════════════════
// TRACKING DOMAIN MODELS
// ═══════════════════════════════════════════════════════════════════════════════

enum TrackerState { discovery, tracking }

class VerseMatch {
  final QuranVerse verse;
  final double score;

  const VerseMatch({required this.verse, required this.score});

  dynamic operator [](String key) {
    if (key == 'surah') return verse.surah;
    if (key == 'ayah') return verse.ayah;
    if (key == 'score') return score;
    if (key == 'text' || key == 'text_uthmani') return verse.textUthmani;
    return null;
  }
}

// ═══════════════════════════════════════════════════════════════════════════════
// UI HIGHLIGHTING CONTROLLER
// ═══════════════════════════════════════════════════════════════════════════════

/// Bridges speech recognition engine output to per-word visual highlighting in the UI.
class HighlightingController extends ChangeNotifier {
  final SherpaEngine _engine;
  final QuranRepository repository;
  final VoidCallback? onAyahChanged;
  bool isTajweed;
  TrackerConfig config;

  TrackerState _state = TrackerState.discovery;
  VerseMatch? _currentMatch;
  final ValueNotifier<int?> activeAyah = ValueNotifier(null);

  int _targetSurah = 1;
  int get targetSurah => _targetSurah;

  // Per-Surah, Per-Ayah Word Status Bookkeeping. Kept in a separate,
  // surah-keyed store so a mid-session retarget (a boundary-crossing verse
  // group, a continuous reading view, …) can keep the surah it's leaving
  // fully highlighted — see [setTargetSurah]'s preserveOtherSurahStates.
  final SurahHighlightStore _highlights = SurahHighlightStore();

  // Debug State
  final ValueNotifier<String> debugRecognizedText = ValueNotifier('');
  final ValueNotifier<int> globalRevision = ValueNotifier(0);

  // Isolate Pipeline
  final PhonemeAlignmentIsolate _alignmentIsolate = PhonemeAlignmentIsolate();
  bool _isolateStarted = false;

  // ASR State
  late final AsrTokenProcessor _tokenProcessor;

  StreamSubscription? _engineSub;
  StreamSubscription<WordMatchedEvent>? _wordSub;

  int _lastResetTime = 0;
  String _lastProcessedText = '';
  bool _expectingNewSegment = false;

  List<ContinuousQuranWord> _currentSurahWords = [];
  List<int> _currentSurahBoundaries = [];

  HighlightingController({
    required this.repository,
    required SherpaEngine engine,
    this.onAyahChanged,
    bool isTajweed = true,
    this.config = const TrackerConfig(),
  })  : _engine = engine,
        isTajweed = repository.isTajweedSupported && isTajweed {
    _tokenProcessor = AsrTokenProcessor(config: config);
    _initIsolate();
    _engineSub = _engine.transcriptionStream.listen(_onResult);
    reset();
  }

  /// Dynamically updates the recitation tracker difficulty or timing at runtime.
  void updateConfig(TrackerConfig newConfig) {
    config = newConfig;
    _tokenProcessor.config = newConfig;
    if (_isolateStarted) {
      _alignmentIsolate.updateConfig(newConfig);
    }
  }

  void setTajweedMode(bool active) {
    final effective = repository.isTajweedSupported && active;
    if (isTajweed == effective) return;
    isTajweed = effective;
    if (_isolateStarted) {
      _alignmentIsolate.setTajweedMode(effective);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _engineSub?.cancel();
    _wordSub?.cancel();
    _alignmentIsolate.stop();
    super.dispose();
  }

  Future<void> _initIsolate() async {
    await _alignmentIsolate.start();
    _isolateStarted = true;
    _alignmentIsolate.updateConfig(config);

    _wordSub = _alignmentIsolate.wordStream.listen(_onIsolateWordMatched);

    if (_targetSurah != 0) {
      _setSurahReference(forceClear: true, startGlobalWord: 0);
    }
  }

  void _setSurahReference({
    bool forceClear = false,
    int startGlobalWord = 0,
  }) {
    if (_targetSurah == 0 || !_isolateStarted) return;
    _currentSurahWords = repository.getSurahWords(_targetSurah);
    if (_currentSurahWords.isEmpty) return;

    final List<String> phonemeWords =
        _currentSurahWords.map((w) => w.phoneme).toList();
    final List<List<WordTajweedRule>> wordRules =
        _currentSurahWords.map((w) => w.rules).toList();
    _currentSurahBoundaries = _calculateBoundaries(phonemeWords);
    final String fullPhonemes = phonemeWords.join('');

    final List<int> ayahStartWords = [
      for (int i = 0; i < _currentSurahWords.length; i++)
        if (i == 0 ||
            _currentSurahWords[i].ayah != _currentSurahWords[i - 1].ayah)
          i,
    ];
    _alignmentIsolate.setSurahReference(
      fullPhonemes,
      _currentSurahBoundaries,
      isTajweed: isTajweed,
      forceClear: forceClear,
      startGlobalWord: startGlobalWord,
      surahNumber: _targetSurah,
      wordRules: wordRules,
      ayahStartWords: ayahStartWords,
    );
  }

  /// Unmatched ASR near a pause; not a verified mistake. Coordinates are
  /// phoneme-word indices; consumers map them to displayed Uthmani words.
  void Function(int surah, int ayah, int phonemeWord, bool uncertain,
      {List<int>? errorLetters,
      int wordLetterCount,
      bool isPauseHint})? onUncertainWord;

  /// v29: a flagged word (amber letter/haraka mistake or red whole
  /// word) with expected vs heard phonemes and ASR stream seconds,
  /// for tap-to-explain and long-press voice comparison.
  void Function(
    int surah,
    int ayah,
    int phonemeWord, {
    required String expectedPhonemes,
    required String heardPhonemes,
    required double startSec,
    required double endSec,
    required bool isHaraka,
    required bool isRed,
    List<int>? errorLetters,
    int wordLetterCount,
  })? onMistakeWord;

  void reviewPause() {
    if (_state == TrackerState.tracking && _isolateStarted) {
      _alignmentIsolate.reviewPause();
    }
  }

  void _onIsolateWordMatched(WordMatchedEvent event) {
    // Ignore delayed results from an earlier Surah after a live retarget.
    if (event.surahNumber != 0 && event.surahNumber != _targetSurah) return;
    final int globalWordId = event.wordId;
    final String cleanAsr = event.cleanAsr;
    // v31 evidence rule: never paint red without expected-vs-heard
    // evidence to show the reader. A red verdict missing either side
    // (e.g. skipped word with nothing heard) downgrades to yellow
    // unsure instead of an unexplained red.
    final bool hasEvidence =
        event.expectedPhonemes.trim().isNotEmpty && cleanAsr.trim().isNotEmpty;
    final bool isRed = event.isRed && hasEvidence;
    final bool downgraded = event.isRed && !hasEvidence;

    if (globalWordId < 0 || globalWordId >= _currentSurahWords.length) return;
    final word = _currentSurahWords[globalWordId];
    final ayahNum = word.ayah;
    final wordIdInAyah = word.wordInAyah;
    final surah = _targetSurah;

    if (event.isUncertain || event.isRed) {
      onMistakeWord?.call(surah, ayahNum, wordIdInAyah,
          expectedPhonemes: event.expectedPhonemes,
          heardPhonemes: cleanAsr,
          startSec: event.startSec,
          endSec: event.endSec,
          isHaraka: event.isHaraka,
          isRed: isRed,
          errorLetters: event.errorLetters,
          wordLetterCount: event.wordLetterCount);
    }
    if (event.isUncertain || downgraded) {
      if (!event.isPauseHint || downgraded) {
        // Genuine tentative verdict: it supersedes any stored verdict
        // from an earlier pass, so a reread revision cannot leave a
        // stale red/green behind in the store. Pause hints are not
        // verdicts and never clear a stored one.
        _highlights.clearWord(surah, ayahNum, wordIdInAyah);
      }
      // Also after finalize(): the stop-flush verdict for the last word
      // arrives after the state leaves tracking and must still render.
      onUncertainWord?.call(surah, ayahNum, wordIdInAyah, true,
          errorLetters: event.errorLetters,
          wordLetterCount: event.wordLetterCount,
          isPauseHint: event.isPauseHint && !downgraded);
      // An amber verdict is still progress: advance the active ayah
      // and notify, or a run of amber words (long madd-heavy ayahs)
      // froze the coordinate/page and the cursor appeared stuck in
      // place while the reader read on. Pause hints are not verdicts
      // and do not advance anything.
      if (!event.isPauseHint || downgraded) {
        if (activeAyah.value != null && ayahNum > activeAyah.value!) {
          for (int a = activeAyah.value!; a < ayahNum; a++) {
            _highlights.markAyahCompleted(surah, a);
          }
          activeAyah.value = ayahNum;
          final v = repository.getVerse(_targetSurah, ayahNum);
          if (v != null) {
            _currentMatch = VerseMatch(verse: v, score: 1.0);
            onAyahChanged?.call();
          }
        }
        notifyListeners();
      }
      return;
    }
    onUncertainWord?.call(surah, ayahNum, wordIdInAyah, false);
    if (isRed) {
      _highlights.markRed(surah, ayahNum, wordIdInAyah);
    } else if (event.isNeutral) {
      _highlights.markNeutral(surah, ayahNum, wordIdInAyah);
      // Reread reset: the ayah being repeated is not completed until
      // the new pass finishes it.
      _highlights.unmarkAyahCompleted(surah, ayahNum);
    } else {
      _highlights.markGreen(surah, ayahNum, wordIdInAyah);
    }

    if (activeAyah.value != ayahNum) {
      if (activeAyah.value != null && ayahNum > activeAyah.value!) {
        for (int a = activeAyah.value!; a < ayahNum; a++) {
          _highlights.markAyahCompleted(surah, a);
        }
      }
      activeAyah.value = ayahNum;
      final v = repository.getVerse(_targetSurah, ayahNum);
      if (v != null) {
        _currentMatch = VerseMatch(verse: v, score: 1.0);
        onAyahChanged?.call();
      }
    }

    if (isTajweed && cleanAsr.isNotEmpty && event.tajweedErrors != null) {
      final List<ReciterError> wordErrors = event.tajweedErrors!
          .map((e) => ReciterError.fromMap(Map<String, dynamic>.from(e)))
          .toList();

      if (wordErrors.isNotEmpty) {
        _highlights.markGreenWordAsYellow(
          surah,
          ayahNum,
          wordIdInAyah,
          wordErrors,
        );
      }
    }

    final verse = repository.getVerse(_targetSurah, ayahNum);
    if (verse != null && wordIdInAyah == verse.phonemeWords.length - 1) {
      _highlights.markAyahCompleted(surah, ayahNum);

      final nextVerse = repository.getNextVerse(_targetSurah, ayahNum);
      if (nextVerse != null) {
        activeAyah.value = nextVerse.ayah;
        _currentMatch = VerseMatch(verse: nextVerse, score: 1.0);
        onAyahChanged?.call();
      }
    }

    if (globalWordId == _currentSurahWords.length - 1) {
      finalize();
    }

    notifyListeners();
  }

  // Public Accessors
  HighlightingController get tracker => this;
  TrackerState get state => _state;
  VerseMatch? get currentMatchedVerse => _currentMatch;

  /// Completed ayahs for the currently targeted surah.
  Set<int> get completedAyahs => _highlights.completedAyahsFor(_targetSurah);

  /// Completed ayahs for any tracked surah — e.g. the surah just left
  /// behind by a [setTargetSurah] retarget with `preserveOtherSurahStates`.
  Set<int> completedAyahsFor(int surah) => _highlights.completedAyahsFor(surah);

  // Word Color Queries
  int _mapToPhonemeIndex(int ayah, int uthmaniIndex, {int? surah}) {
    final s = surah ?? _targetSurah;
    if (s == 0) return uthmaniIndex;
    final verse = repository.getVerse(s, ayah);
    if (verse == null ||
        uthmaniIndex < 0 ||
        uthmaniIndex >= verse.wordMap.length) {
      return uthmaniIndex;
    }
    return verse.wordMap[uthmaniIndex];
  }

  /// [surah] defaults to the currently targeted surah; pass it explicitly to
  /// read another tracked surah's highlights (e.g. after a
  /// `preserveOtherSurahStates` retarget moved tracking past it).
  bool isWordGreen(int ayah, int wordIndex, {int? surah}) {
    if (isWordRed(ayah, wordIndex, surah: surah)) return false;
    final s = surah ?? _targetSurah;
    final int pIdx = _mapToPhonemeIndex(ayah, wordIndex, surah: s);
    return _highlights.isGreen(s, ayah, pIdx);
  }

  bool isWordRed(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? _targetSurah;
    final int pIdx = _mapToPhonemeIndex(ayah, wordIndex, surah: s);
    return _highlights.isRed(s, ayah, pIdx);
  }

  bool isWordYellow(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? _targetSurah;
    final int pIdx = _mapToPhonemeIndex(ayah, wordIndex, surah: s);
    return _highlights.isYellow(s, ayah, pIdx);
  }

  bool isWordNeutral(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? _targetSurah;
    final int pIdx = _mapToPhonemeIndex(ayah, wordIndex, surah: s);
    return _highlights.isNeutral(s, ayah, pIdx);
  }

  List<ReciterError>? getWordErrors(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? _targetSurah;
    final int pIdx = _mapToPhonemeIndex(ayah, wordIndex, surah: s);
    return _highlights.errorsFor(s, ayah, pIdx);
  }

  // Surah / Ayah Management
  /// Sets the actively tracked surah, reloading its phoneme reference.
  ///
  /// By default every other surah's tracked highlights are wiped too (the
  /// pre-existing behavior — appropriate for starting a fresh, unrelated
  /// session). Pass [preserveOtherSurahStates]: true when retargeting
  /// mid-session across a surah boundary (a verse group spanning two
  /// surahs, a continuous reading view, …) so the surah being left keeps
  /// its already-committed highlights — read them back afterwards with
  /// [isWordGreen] etc. and an explicit `surah:` argument, or
  /// [completedAyahsFor]. Set [clearTargetSurah] to `false` when navigating back
  /// to an already-tracked surah and its existing highlights should be retained.
  Future<void> setTargetSurah(
    int surah, {
    bool preserveOtherSurahStates = false,
    bool clearTargetSurah = true,
  }) async {
    _targetSurah = surah;
    _currentMatch = null;
    activeAyah.value = null;
    _highlights.clearForRetarget(
      surah,
      preserveOtherSurahs: preserveOtherSurahStates,
      clearTargetSurah: clearTargetSurah,
    );
    globalRevision.value++;
    notifyListeners();
    await repository.loadSurahAsync(surah);
    _currentSurahWords = repository.getSurahWords(surah);
    reset();
  }

  /// Experimental live retarget. Changes the alignment reference without
  /// stopping capture or resetting the Sherpa stream. The caller must gate
  /// ambiguous search results and reject stale session callbacks.
  Future<bool> reanchorLive(int surah, int ayah,
      {bool Function()? stillActive, int wordOffset = 0}) async {
    await repository.loadSurahAsync(surah);
    if (_state != TrackerState.tracking ||
        (stillActive != null && !stillActive())) return false;
    final verse = repository.getVerse(surah, ayah);
    if (verse == null) return false;
    // Cursor lands at the matched word offset inside the ayah (free
    // recitation starting mid-ayah), not back at the ayah start.
    final start = repository.getAyahStartGlobalIndex(surah, ayah) +
        wordOffset.clamp(0, verse.phonemeWords.length);
    _targetSurah = surah;
    _currentSurahWords = repository.getSurahWords(surah);
    _currentMatch = VerseMatch(verse: verse, score: 1.0);
    activeAyah.value = ayah;
    if (_isolateStarted)
      _setSurahReference(forceClear: true, startGlobalWord: start);
    // Retain the ASR and token processor; the next partial result can be aligned
    // against the new reference without discarding microphone samples.
    _lastProcessedText = '';
    _expectingNewSegment = true;
    globalRevision.value++;
    notifyListeners();
    return true;
  }

  /// Wipes every tracked surah's highlights.
  void clearHighlights() {
    _highlights.clearAll();
    globalRevision.value++;
    notifyListeners();
  }

  /// Wipes only [surah]'s highlights, leaving every other tracked surah
  /// untouched.
  void clearHighlightsForSurah(int surah) {
    _highlights.clearSurah(surah);
    globalRevision.value++;
    notifyListeners();
  }

  void clearHighlightsFromAyah(int startAyah) {
    _highlights.clearSurahFromAyah(_targetSurah, startAyah);
    globalRevision.value++;
    notifyListeners();
  }

  void setManualAyah(int surah, int ayah) {
    if (_targetSurah != surah) return;
    final verse = repository.getVerse(surah, ayah);
    if (verse != null) {
      _currentMatch = VerseMatch(verse: verse, score: 1.0);
      activeAyah.value = ayah;

      final int startWord = repository.getAyahStartGlobalIndex(surah, ayah);

      int wordOffset = 0;
      for (int i = 0; i < verse.phonemeWords.length; i++) {
        if (_highlights.isUnspoken(surah, ayah, i)) {
          wordOffset = i;
          break;
        }
      }

      if (_isolateStarted) {
        _alignmentIsolate.jumpToWord(startWord + wordOffset);
      }

      _engine.resetBuffer();
      _tokenProcessor.reset();
      _lastProcessedText = '';
      _expectingNewSegment = true;
      _lastResetTime = DateTime.now().millisecondsSinceEpoch;
      onAyahChanged?.call();
      notifyListeners();
    }
  }

  List<int> _calculateBoundaries(List<String> words) {
    final List<int> bounds = [];
    int cursor = 0;
    for (final w in words) {
      bounds.add(cursor);
      cursor += w.replaceAll(' ', '').length;
    }
    bounds.add(cursor);
    return bounds;
  }

  void feed(Float32List audioChunk, {bool isFinal = false}) {
    if (_state == TrackerState.discovery) return;
    _engine.transcribe(audioChunk, isFinal: isFinal);
  }

  // Lifecycle
  void reset() {
    _state = TrackerState.tracking;
    _currentSurahWords = repository.getSurahWords(_targetSurah);
    final verse = repository.getVerse(_targetSurah, 1);
    _currentMatch = verse != null ? VerseMatch(verse: verse, score: 1.0) : null;
    activeAyah.value = _currentMatch?.verse.ayah ?? 1;
    if (_isolateStarted) {
      _setSurahReference(forceClear: true, startGlobalWord: 0);
    }
    _engine.resetBuffer();
    _tokenProcessor.reset();
    _lastProcessedText = '';
    _expectingNewSegment = false;
    _lastResetTime = DateTime.now().millisecondsSinceEpoch;
    onAyahChanged?.call();
    notifyListeners();
  }

  void finalize() {
    // Give the pending last word its verdict before stopping.
    if (_isolateStarted) _alignmentIsolate.flushPending();
    _state = TrackerState.discovery;
    _engine.resetBuffer();
    _tokenProcessor.reset();
    notifyListeners();
  }

  void resumeTracking() {
    _state = TrackerState.tracking;
    final int targetAyah = activeAyah.value ?? 1;

    // When starting a recording session on an ayah, clear this ayah and
    // subsequent ayahs to start fresh, preserving earlier completed ayahs.
    clearHighlightsFromAyah(targetAyah);

    final int startGlobalWord =
        repository.getAyahStartGlobalIndex(_targetSurah, targetAyah);
    if (_isolateStarted) {
      _alignmentIsolate.jumpToWord(startGlobalWord);
    }

    _engine.resetBuffer();
    _tokenProcessor.reset();
    _lastProcessedText = '';
    _expectingNewSegment = true;
    _lastResetTime = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
  }

  void startRecordingSession() {
    resumeTracking();
  }

  /// Watchdog recovery: the recognizer glitched (audio flowing but no
  /// tokens). Reset the recognizer session in place — same position,
  /// same highlights — exactly what toggling listening off/on did,
  /// without the user touching anything.
  void recoverRecognizerSession() {
    if (_state != TrackerState.tracking) return;
    _engine.resetBuffer();
    _tokenProcessor.reset();
    _lastProcessedText = '';
    _expectingNewSegment = true;
    _lastResetTime = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
  }

  void unloadEngine() {
    _state = TrackerState.discovery;
    _engine.destroy();
    _alignmentIsolate.stop();
    notifyListeners();
  }

  Future<void> reloadEngine() async {
    await _engine.initialize();
    notifyListeners();
  }

  void forceActiveAyah(QuranVerse verse) {
    _state = TrackerState.tracking;
    _currentMatch = VerseMatch(verse: verse, score: 1.0);
    activeAyah.value = verse.ayah;
    _lastProcessedText = '';
    notifyListeners();
  }

  void flushAndResetForNextAyah() {}

  // ASR Ingestion
  void _onResult(TranscriptionResult result) {
    if (_state == TrackerState.discovery) return;
    if (_currentMatch == null) return;

    if (result.startTime < _lastResetTime ||
        result.streamEpoch != _engine.currentStreamEpoch) {
      return;
    }

    final ProcessedAudioStream stream = _tokenProcessor.process(result);
    final String asrText = stream.tokens.join('');
    debugRecognizedText.value = asrText;

    if (stream.tokens.length > 8000) {
      _engine.resetBuffer();
      _tokenProcessor.reset();
      _lastProcessedText = '';
      return;
    }

    if (stream.tokens.isEmpty) {
      _lastProcessedText = '';
      return;
    }

    bool isNewSegment = false;
    if (_expectingNewSegment) {
      isNewSegment = true;
      _expectingNewSegment = false;
    }

    if (stream.tokens.isNotEmpty && _isolateStarted) {
      if (!isNewSegment && asrText == _lastProcessedText) {
        return;
      }
      _lastProcessedText = asrText;

      final List<double> charDurations = stream.charDurations;

      _alignmentIsolate.syncStream(
        asrText,
        charDurations,
        isNewSegment,
        _currentMatch?.verse.ayah ?? 0,
      );
    }

    _lastProcessedText = asrText;
  }
}
