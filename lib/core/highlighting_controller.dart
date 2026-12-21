import 'dart:async';
import 'package:flutter/material.dart';
import 'package:recite_quran/recite_quran.dart' as rq;
export 'package:recite_quran/recite_quran.dart' hide HighlightingController;

import 'app_state.dart';
import 'word_voice_store.dart';
import '../audio/quran_audio_service.dart';
import '../ui/widgets/dialogs/dialog_service.dart';

/// Recitation & Audio playback source.
enum RecitationSource {
  none,
  localAsr,
  maglisRemote,
  audioPlayback,
}

// ─────────────────────────────────────────────────────────────────────────────
// Quran Coordinate Packing & Arithmetic
// ─────────────────────────────────────────────────────────────────────────────

/// Centralized Quran Coordinate Arithmetic & Packing.
/// Replaces ad-hoc bit shifting and frees Mushaf and UI layers from importing networking controllers.
abstract final class QuranCoordinate {
  /// Packs (surah, ayah, word0) into a single compact 32-bit integer:
  /// ((surah & 0xFF) << 20) | ((ayah & 0xFFF) << 8) | (word0 & 0xFF)
  static int packWordKey(int surah, int ayah, int word0) =>
      ((surah & 0xFF) << 20) | ((ayah & 0xFFF) << 8) | (word0 & 0xFF);

  /// Unpacks a 32-bit packed word key into (surah, ayah, word0).
  static (int surah, int ayah, int word0) unpackWordKey(int key) => (
        (key >> 20) & 0xFF,
        (key >> 8) & 0xFFF,
        key & 0xFF,
      );

  /// Packs (surah, ayah) into a 32-bit integer: (surah << 16) | (ayah & 0xFFFF)
  static int packAyahKey(int surah, int ayah) =>
      ((surah & 0xFFFF) << 16) | (ayah & 0xFFFF);

  /// Unpacks a 32-bit packed ayah key into (surah, ayah).
  static (int surah, int ayah) unpackAyahKey(int key) => (
        (key >> 16) & 0xFFFF,
        key & 0xFFFF,
      );
}

/// HighlightStore
///
/// High-performance flat O(1) bit-packed key store for Quran word highlight states
/// (1: Green, 2: Yellow, 3: Red, 4: Neutral) and Tajweed recitation errors.
/// Serves as the single source of truth for all producers (Local ASR, Remote Maglis, and Audio Playback).
class HighlightStore {
  // Key: QuranCoordinate.packWordKey(surah, ayah, word0) -> status (1..4)
  final Map<int, int> _states = {};

  // Key: QuranCoordinate.packWordKey(surah, ayah, word0) -> errors
  final Map<int, List<rq.ReciterError>> _errors = {};

  // Completed ayahs per surah: surah -> Set of ayah numbers (1-based)
  final Map<int, Set<int>> _completedAyahs = {};

  // Fast count of highlights per (surah, ayah)
  final Map<int, int> _ayahHighlightCounts = {};

  // ── Writes ──

  void setWordStatus(
    int surah,
    int ayah,
    int wordIndex,
    int status, [
    List<rq.ReciterError>? errors,
  ]) {
    final key = QuranCoordinate.packWordKey(surah, ayah, wordIndex);
    final ayahKey = QuranCoordinate.packAyahKey(surah, ayah);
    final prev = _states[key];
    if (prev == null || prev == 0) {
      _ayahHighlightCounts[ayahKey] = (_ayahHighlightCounts[ayahKey] ?? 0) + 1;
    }
    _states[key] = status;
    if (errors != null && errors.isNotEmpty && status == 2) {
      _errors[key] = errors;
    } else if (status != 2 || prev != 2) {
      _errors.remove(key);
    }
    // Re-asserting yellow without new error detail (e.g. a cumulative
    // snapshot merge) keeps the stored detail: absent evidence never erases
    // existing evidence. Detail only clears when the verdict itself changes.
  }

  void markGreen(int surah, int ayah, int wordIndex) =>
      setWordStatus(surah, ayah, wordIndex, 1);

  void markYellow(
    int surah,
    int ayah,
    int wordIndex, [
    List<rq.ReciterError>? errors,
  ]) =>
      setWordStatus(surah, ayah, wordIndex, 2, errors);

  void markRed(int surah, int ayah, int wordIndex) =>
      setWordStatus(surah, ayah, wordIndex, 3);

  void markNeutral(int surah, int ayah, int wordIndex) =>
      setWordStatus(surah, ayah, wordIndex, 4);

  /// Removes a word's stored verdict entirely (back to unspoken), e.g.
  /// when a reread revision replaces a red/yellow verdict with a
  /// tentative uncertain one that lives outside the store.
  void clearWord(int surah, int ayah, int wordIndex) {
    final key = QuranCoordinate.packWordKey(surah, ayah, wordIndex);
    if (_states.remove(key) != null) {
      final ayahKey = QuranCoordinate.packAyahKey(surah, ayah);
      final count = (_ayahHighlightCounts[ayahKey] ?? 1) - 1;
      if (count <= 0) {
        _ayahHighlightCounts.remove(ayahKey);
      } else {
        _ayahHighlightCounts[ayahKey] = count;
      }
    }
    _errors.remove(key);
  }

  void markAyahCompleted(int surah, int ayah) {
    (_completedAyahs[surah] ??= {}).add(ayah);
  }

  void unmarkAyahCompleted(int surah, int ayah) {
    _completedAyahs[surah]?.remove(ayah);
  }

  // ── Reads ──

  int getWordStatus(int surah, int ayah, int wordIndex) =>
      _states[QuranCoordinate.packWordKey(surah, ayah, wordIndex)] ?? 0;

  bool isGreen(int surah, int ayah, int wordIndex) =>
      getWordStatus(surah, ayah, wordIndex) == 1;

  bool isYellow(int surah, int ayah, int wordIndex) =>
      getWordStatus(surah, ayah, wordIndex) == 2;

  bool isRed(int surah, int ayah, int wordIndex) =>
      getWordStatus(surah, ayah, wordIndex) == 3;

  bool isNeutral(int surah, int ayah, int wordIndex) =>
      getWordStatus(surah, ayah, wordIndex) == 4;

  bool isRead(int surah, int ayah, int wordIndex) =>
      getWordStatus(surah, ayah, wordIndex) > 0;

  List<rq.ReciterError>? errorsFor(int surah, int ayah, int wordIndex) {
    if (!isYellow(surah, ayah, wordIndex)) return null;
    return _errors[QuranCoordinate.packWordKey(surah, ayah, wordIndex)];
  }

  Set<int> completedAyahsFor(int surah) =>
      _completedAyahs[surah] ?? const <int>{};

  /// High-speed O(1) check if a specific ayah has any stored highlights.
  bool hasAyahHighlights(int surah, int ayah) =>
      (_ayahHighlightCounts[QuranCoordinate.packAyahKey(surah, ayah)] ?? 0) > 0;

  bool get hasHighlights => _states.isNotEmpty;

  /// Builds radix-16 snapshot map for network synchronization.
  Map<String, int> buildSnapshotMap() {
    final map = <String, int>{};
    for (final e in _states.entries) {
      map[e.key.toRadixString(16)] = e.value;
    }
    return map;
  }

  // ── Clearing ──

  void clearAll() {
    _states.clear();
    _errors.clear();
    _completedAyahs.clear();
    _ayahHighlightCounts.clear();
  }

  void clearSurah(int surah) {
    _states.removeWhere(
        (key, _) => QuranCoordinate.unpackWordKey(key).$1 == surah);
    _errors.removeWhere(
        (key, _) => QuranCoordinate.unpackWordKey(key).$1 == surah);
    _completedAyahs.remove(surah);
    _ayahHighlightCounts.removeWhere(
        (key, _) => QuranCoordinate.unpackAyahKey(key).$1 == surah);
  }

  void clearAllExceptSurah(int keepSurah) {
    _states.removeWhere(
        (key, _) => QuranCoordinate.unpackWordKey(key).$1 != keepSurah);
    _errors.removeWhere(
        (key, _) => QuranCoordinate.unpackWordKey(key).$1 != keepSurah);
    _completedAyahs.removeWhere((s, _) => s != keepSurah);
    _ayahHighlightCounts.removeWhere(
        (key, _) => QuranCoordinate.unpackAyahKey(key).$1 != keepSurah);
  }

  void clearSurahFromAyah(int surah, int startAyah) {
    _completedAyahs[surah]?.removeWhere((ayah) => ayah >= startAyah);
    _completedAyahs.removeWhere((s, _) => s > surah);
    _states.removeWhere((key, _) {
      final (s, a, _) = QuranCoordinate.unpackWordKey(key);
      return s > surah || (s == surah && a >= startAyah);
    });
    _errors.removeWhere((key, _) {
      final (s, a, _) = QuranCoordinate.unpackWordKey(key);
      return s > surah || (s == surah && a >= startAyah);
    });
    _ayahHighlightCounts.removeWhere((key, _) {
      final (s, a) = QuranCoordinate.unpackAyahKey(key);
      return s > surah || (s == surah && a >= startAyah);
    });
  }
}

/// One flagged word: what should have been read vs what the system
/// heard, for the tap explanation and voice comparison sheets.
class WordMistake {
  final String expectedPhonemes;
  final String heardPhonemes;
  final bool isHaraka;
  final bool isRed;
  final List<int> errorLetters;
  final int wordLetterCount;
  const WordMistake({
    required this.expectedPhonemes,
    required this.heardPhonemes,
    required this.isHaraka,
    required this.isRed,
    required this.errorLetters,
    required this.wordLetterCount,
  });
}

/// HighlightingController
///
/// Decoupled, single-source-of-truth recitation and playback controller.
/// Extends [rq.HighlightingController] to serve local ASR dictation, collaborative
/// Maglis WebRTC sessions, and audio playback tracking through a unified API.
///
/// Presentation layers (Mushaf, VerseList, dialogs, overlays) observe this single
/// controller. They never need separate branches or conditional code per mode.
class HighlightingController extends rq.HighlightingController {
  final HighlightStore _store = HighlightStore();
  // Local-only tentative amber words; never merge these into remote
  // verdict snapshots.
  final Set<int> _uncertainWords = {};

  /// Subset of uncertain/held words that are only pause hints
  /// (unmatched speech at a pause), not committed verdicts. Pause
  /// amber clears once recitation passes the word — including into a
  /// later ayah. Genuine letter/harakat amber (error letters) is not
  /// in this set and is never auto-cleared by being passed.
  final Set<int> _pauseHintKeys = {};

  /// v29: tentative amber verdicts are HELD before painting. Streaming
  /// ASR verdicts lag ~2 words behind speech, so a word read correctly
  /// was painted yellow when the reader was already 2-3 words ahead,
  /// then flipped green once following words landed. Holding the paint
  /// for a short window lets that resolution arrive first: if the word
  /// is passed/cleared while held, yellow never shows. A genuine letter
  /// mistake still paints amber+red letter, just after the hold.
  final Map<int, Timer> _pendingUncertain = {};
  static const Duration _uncertainHold = Duration(milliseconds: 1400);

  /// Words whose amber paint is held but which the reader has already
  /// passed. They count as READ for the lead cursor (and hifz unblur)
  /// from the moment the verdict arrives, even though the amber paint
  /// itself waits out the hold: previously a held word still looked
  /// unread, so the cursor parked on it for the whole hold and, with
  /// several ambers in a row, tracking visibly lagged/stayed in place
  /// behind the recitation (Al-Baqarah 183-184 report).
  final Set<int> _heldUncertainKeys = {};

  /// Letter-level mistakes: word key -> (error consonant positions,
  /// word consonant count). Rendered as amber word, red letter(s).
  final Map<int, ({List<int> letters, int count})> _errorLetters = {};

  ({List<int> letters, int count})? errorLettersFor(
          int surah, int ayah, int wordIndex) =>
      _errorLetters[QuranCoordinate.packWordKey(surah, ayah, wordIndex)];

  /// v29 mistake records for tap-to-explain / long-press compare.
  final Map<int, WordMistake> _mistakes = {};
  WordMistake? mistakeFor(int surah, int ayah, int wordIndex) =>
      _mistakes[QuranCoordinate.packWordKey(surah, ayah, wordIndex)];

  /// Harakat mistakes render purple (tajweed category), not yellow.
  bool isHarakaWord(int surah, int ayah, int wordIndex) =>
      mistakeFor(surah, ayah, wordIndex)?.isHaraka ?? false;

  /// A tentative local-ASR correction, not a confidence-calibrated verdict.
  /// Remote and playback highlights do not use this callback.
  void Function(int surah, int ayah, int wordIndex)? onPossibleCorrection;

  /// New local tracker observations; these are not verified recitation errors.
  void Function(int surah, int ayah, int wordIndex, int status)?
      onLocalWordObservation;

  // Remote Maglis state
  int _remoteTargetSurah = 0;
  int? _remoteActiveWord;
  bool _isRemoteReciting = false;

  // Manual selection state
  int _manualTargetSurah = 0;

  // ── Retarget window ──
  //
  // A cross-surah merge (setTargetSurah / setManualAyah retargeting the
  // engine) makes the package write transient coordinates through the shared
  // activeAyah notifier: first a null wipe, then reset() hard-codes ayah 1
  // and notifies mid-merge. Those writes are merge noise, not coordinate
  // truth — a view that follows the coordinate would chase them (flip to the
  // surah's first page, then flip back). [isCoordinateSettled] reports the
  // window; the merge's final write re-broadcasts the settled coordinate,
  // which is what the view follows.
  bool _isRetargeting = false;
  bool get isCoordinateSettled => !_isRetargeting;

  // Last (surah, ayah) the ingestion ran for — drives the coordinate-advance
  // catch-up in [_ingestEngineState].
  ({int surah, int ayah})? _lastIngestedCoordinate;

  void _beginRetarget() => _isRetargeting = true;

  void _endRetarget() {
    if (!_isRetargeting) return;
    _isRetargeting = false;
    // The coordinate may have been re-pointed during the window (rapid
    // re-selection wins over the stale merge). Re-broadcast once so the view
    // re-follows whatever coordinate is settled now.
    notifyListeners();
  }

  // Audio Playback state
  int? _audioSurah;
  int? _audioAyah;
  int? _audioWordIndex;
  bool _isAudioPlaying = false;
  bool _isAudioBuffering = false;
  bool _isAudioPaused = false;

  HighlightingController({
    required super.repository,
    required super.engine,
    super.onAyahChanged,
    super.isTajweed = true,
    super.config = const rq.TrackerConfig(),
  }) {
    onUncertainWord = _handleUncertainWord;
    onMistakeWord = _handleMistakeWord;
  }

  void _handleMistakeWord(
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
    int wordLetterCount = 0,
  }) {
    final verse = repository.getVerse(surah, ayah);
    if (verse == null) return;
    for (int w = 0; w < verse.uthmaniWords.length; w++) {
      final mapped = w < verse.wordMap.length ? verse.wordMap[w] : w;
      if (mapped != phonemeWord) continue;
      final key = QuranCoordinate.packWordKey(surah, ayah, w);
      _mistakes[key] = WordMistake(
        expectedPhonemes: expectedPhonemes,
        heardPhonemes: heardPhonemes,
        isHaraka: isHaraka,
        isRed: isRed,
        errorLetters: errorLetters ?? const [],
        wordLetterCount: wordLetterCount,
      );
      // Cut the reader's own voice for this word from the mic buffer.
      WordVoiceStore.instance.storeClip(key, startSec, endSec);
    }
  }

  void _handleUncertainWord(
      int surah, int ayah, int phonemeWord, bool uncertain,
      {List<int>? errorLetters,
      int wordLetterCount = 0,
      bool isPauseHint = false}) {
    if (isAudioActive || isRemoteReciting || _isRetargeting) return;
    final verse = repository.getVerse(surah, ayah);
    if (verse == null) return;
    for (int w = 0; w < verse.uthmaniWords.length; w++) {
      final mapped = w < verse.wordMap.length ? verse.wordMap[w] : w;
      if (mapped != phonemeWord) continue;
      final key = QuranCoordinate.packWordKey(surah, ayah, w);
      if (!uncertain) {
        // Resolved by a following verdict (green/red/yellow/neutral).
        // The verdict itself is ingested from the engine store, which
        // also clears stale mistake/letter records on a downgrade.
        final held = _pendingUncertain.remove(key);
        held?.cancel();
        _heldUncertainKeys.remove(key);
        _pauseHintKeys.remove(key);
        if (_uncertainWords.remove(key)) {
          _errorLetters.remove(key);
          onLocalWordObservation?.call(surah, ayah, w, 0);
          globalRevision.value++;
          notifyListeners();
        }
        continue;
      }
      if (isPauseHint) {
        // A pause hint never downgrades an existing verdict or a
        // genuine tentative amber already held/painted for the word.
        if (_store.getWordStatus(surah, ayah, w) != 0 ||
            _uncertainWords.contains(key) ||
            _pendingUncertain.containsKey(key)) {
          continue;
        }
        _pauseHintKeys.add(key);
      } else {
        // Genuine tentative verdict (letter/harakat amber or an
        // evidence-less red downgrade). It supersedes a pause hint
        // and downgrades a stored verdict from an earlier pass: a
        // reread that now reads unsure must not stay red/yellow.
        _pauseHintKeys.remove(key);
        if (_uncertainWords.contains(key)) {
          if (errorLetters != null && errorLetters.isNotEmpty) {
            _errorLetters[key] =
                (letters: errorLetters, count: wordLetterCount);
            globalRevision.value++;
            notifyListeners();
          }
          continue;
        }
        if (_store.getWordStatus(surah, ayah, w) != 0) {
          _store.clearWord(surah, ayah, w);
        }
        // Replace any held pause-hint timer so its captured (empty)
        // letter detail cannot swallow this genuine verdict.
        _pendingUncertain.remove(key)?.cancel();
      }
      // Hold the amber paint (see _pendingUncertain): only paint if
      // still unresolved after the hold window. The word counts as
      // read for the cursor right away, and listeners are notified
      // now so the cursor moves with the recitation instead of
      // waiting out the hold parked on this word.
      if (!isPauseHint) {
        _heldUncertainKeys.add(key);
        globalRevision.value++;
        notifyListeners();
      }
      _pendingUncertain[key] = Timer(_uncertainHold, () {
        _pendingUncertain.remove(key);
        _heldUncertainKeys.remove(key);
        if (_store.getWordStatus(surah, ayah, w) != 0) {
          _pauseHintKeys.remove(key);
          return;
        }
        if (errorLetters != null && errorLetters.isNotEmpty) {
          _errorLetters[key] =
              (letters: errorLetters, count: wordLetterCount);
        }
        if (_uncertainWords.add(key)) {
          onLocalWordObservation?.call(surah, ayah, w, 5);
          globalRevision.value++;
          notifyListeners();
        }
      });
    }
  }

  /// Drops tentative-amber state (held timers, pause hints, letter and
  /// mistake records) for every key matching [where]. Held timers must
  /// be cancelled or they would repaint amber onto a cleared word.
  void _clearTentativeMetadata(bool Function(int key) where) {
    for (final key in _pendingUncertain.keys.where(where).toList()) {
      _pendingUncertain.remove(key)?.cancel();
    }
    _uncertainWords.removeWhere(where);
    _heldUncertainKeys.removeWhere(where);
    _pauseHintKeys.removeWhere(where);
    _errorLetters.removeWhere((key, _) => where(key));
    _mistakes.removeWhere((key, _) => where(key));
  }

  // ── Package → Controller ingestion (the only read boundary) ──

  /// The package reports; the controller saves. Every package event ends in
  /// [notifyListeners], so the engine's verdicts are pulled into the flat
  /// store HERE — before any listener sees the notification. Afterwards all
  /// queries, the paint path included, are pure O(1) store reads:
  /// package → controller → view, one direction, no fallback reads.
  @override
  void notifyListeners() {
    _ingestEngineState();
    super.notifyListeners();
  }

  /// Receives the package's latest verdicts (word states + completed ayahs)
  /// into the store. Idempotent and cheap: a word already saved is never
  /// re-read from the engine or overwritten, and the gate bails instantly
  /// whenever no package session is live.
  void _ingestEngineState() {
    // Gate on the package's own session state: verdicts only exist when actively tracking.
    // Bail immediately when idle, browsing, paused, or stopped to avoid heavy
    // verse lookups and word checks on every notifyListeners() tick.
    if (super.state != rq.TrackerState.tracking) return;
    // Gate on non-ASR sources: audio playback, remote Maglis packets, and retargeting
    // drive _store directly at their own boundaries and must never query the engine.
    if (isAudioActive || isRemoteReciting || _isRetargeting) return;
    final int? ayah = activeAyah.value;
    if (ayah == null) return;
    final int surah = targetSurah;
    if (surah == 0) return;

    // Coordinate-advance catch-up. The package writes the next ayah into the
    // coordinate BEFORE notifying: an ayah's last-word event both commits the
    // word and advances the coordinate in the same synchronous block, so
    // reading only the coordinate's ayah would lose the finished ayah's final
    // verdicts. One general rule, reanchor jumps included: on a forward move
    // within the same surah, ingest every ayah the coordinate passed. The
    // store-first skip keeps verdicts already saved (e.g. by Maglis packets)
    // untouched, and only words the package actually gave a verdict for are
    // received — bulk-completed-but-unspoken ayahs stay unsaved.
    final last = _lastIngestedCoordinate;
    if (last != null && last.surah == surah && ayah > last.ayah) {
      for (int a = last.ayah; a < ayah; a++) {
        _ingestAyah(surah, a);
      }
    }
    _lastIngestedCoordinate = (surah: surah, ayah: ayah);
    _ingestAyah(surah, ayah);

    // Receive completed-ayah marks too — including the package's bulk
    // completion of skipped ayahs.
    final mine = _store.completedAyahsFor(surah);
    final engineCompleted = super.completedAyahsFor(surah);
    if (engineCompleted.length != mine.length) {
      for (final a in engineCompleted) {
        if (!mine.contains(a)) {
          _store.markAyahCompleted(surah, a);
        }
      }
    }
  }

  /// Receives one ayah's word verdicts from the package into the store,
  /// reconciling every word against the engine's current verdict.
  /// A reread/revision may downgrade a stored verdict (red -> green,
  /// red/yellow -> neutral, yellow -> green) as well as upgrade it:
  /// the store must follow the engine, never freeze the first verdict
  /// it saved. Words the engine has no verdict for are left untouched
  /// (manual/reanchor marks and tentative amber live outside it).
  void _ingestAyah(int surah, int ayah) {
    final verse = repository.getVerse(surah, ayah);
    if (verse == null) return;
    final int wordCount = verse.uthmaniWords.length;
    for (int w0 = 0; w0 < wordCount; w0++) {
      // Engine verdict: 1 green, 2 yellow (tajweed), 3 red, 4 neutral.
      final int engineStatus;
      if (super.isWordRed(ayah, w0, surah: surah)) {
        engineStatus = 3;
      } else if (super.isWordYellow(ayah, w0, surah: surah)) {
        engineStatus = 2;
      } else if (super.isWordGreen(ayah, w0, surah: surah)) {
        engineStatus = 1;
      } else if (super.isWordNeutral(ayah, w0, surah: surah)) {
        engineStatus = 4;
      } else {
        // Unspoken or tentative amber: nothing to ingest, and later
        // words may still carry revisions, so keep scanning.
        continue;
      }
      if (engineStatus == 4) {
        // Reread reset: not completed until the new pass finishes it.
        _store.unmarkAyahCompleted(surah, ayah);
      }
      final int current = _store.getWordStatus(surah, ayah, w0);
      if (engineStatus == current) {
        if (engineStatus == 2) {
          final errors = super.getWordErrors(ayah, w0, surah: surah);
          if (errors != null && errors.isNotEmpty) {
            _store.markYellow(surah, ayah, w0, errors);
          }
        }
        continue;
      }
      final key = QuranCoordinate.packWordKey(surah, ayah, w0);
      // The engine verdict supersedes any tentative amber for the word.
      _pendingUncertain.remove(key)?.cancel();
      _heldUncertainKeys.remove(key);
      _pauseHintKeys.remove(key);
      _uncertainWords.remove(key);
      _errorLetters.remove(key);
      switch (engineStatus) {
        case 1:
          _store.markGreen(surah, ayah, w0);
          // Downgrade to green: the mistake record is stale.
          _mistakes.remove(key);
          onLocalWordObservation?.call(surah, ayah, w0, 1);
        case 2:
          _store.markYellow(
              surah, ayah, w0, super.getWordErrors(ayah, w0, surah: surah));
          _mistakes.remove(key);
          onLocalWordObservation?.call(surah, ayah, w0, 2);
        case 3:
          _store.markRed(surah, ayah, w0);
          onLocalWordObservation?.call(surah, ayah, w0, 3);
          onPossibleCorrection?.call(surah, ayah, w0);
        case 4:
          _store.markNeutral(surah, ayah, w0);
          // Neutral (reread rewind): old mistake/letter records clear
          // so the repeated recitation is judged fresh.
          _mistakes.remove(key);
      }
    }
    _resolvePassedUncertain(surah, ayah, wordCount);
  }

  /// A pause hint that recitation has passed — a following word green
  /// in the same ayah, or any green word in a later ayah of the surah
  /// — was lag/partial speech, not a mistake: clear its amber and mark
  /// it green so correct reading never stays yellow. Genuine
  /// letter/harakat amber is a committed verdict and is never erased
  /// by being passed; only a reread revision can downgrade it.
  void _resolvePassedUncertain(int surah, int ayah, int wordCount) {
    int lastGreen = -1;
    for (int w = 0; w < wordCount; w++) {
      if (_store.getWordStatus(surah, ayah, w) == 1) lastGreen = w;
    }
    if (lastGreen < 0) return;
    // Snapshot: clearing mutates _pauseHintKeys.
    for (final key in _pauseHintKeys.toList()) {
      final (s, a, w) = QuranCoordinate.unpackWordKey(key);
      if (s != surah) continue;
      final bool passed = a < ayah || (a == ayah && w < lastGreen);
      if (!passed) continue;
      _pauseHintKeys.remove(key);
      _pendingUncertain.remove(key)?.cancel();
      _heldUncertainKeys.remove(key);
      _uncertainWords.remove(key);
      _errorLetters.remove(key);
      _mistakes.remove(key);
      if (_store.getWordStatus(s, a, w) == 0) {
        _store.markGreen(s, a, w);
        onLocalWordObservation?.call(s, a, w, 1);
      }
      globalRevision.value++;
    }
  }

  /// The active source driving highlighting/progress.
  RecitationSource get activeSource {
    if (_isRemoteReciting) return RecitationSource.maglisRemote;
    if (isAudioActive) return RecitationSource.audioPlayback;
    if (activeAyah.value != null && !isAudioActive && !_isRemoteReciting) {
      return RecitationSource.localAsr;
    }
    return RecitationSource.none;
  }

  // ── Remote Maglis Recitation State ──

  /// Whether a remote peer in a Maglis session is currently reciting.
  bool get isRemoteReciting => _isRemoteReciting;

  // ── Audio Playback State ──

  /// Whether Quran verse/word audio playback or buffering is currently active.
  bool get isAudioActive =>
      (_isAudioPlaying || _isAudioBuffering) &&
      _audioSurah != null &&
      _audioAyah != null;

  bool get isAudioPlaying => _isAudioPlaying;
  bool get isAudioBuffering => _isAudioBuffering;
  bool get isAudioPaused =>
      _isAudioPaused && _audioSurah != null && _audioAyah != null;
  int? get audioSurah => _audioSurah;
  int? get audioAyah => _audioAyah;
  int? get audioWordIndex => _audioWordIndex;

  /// Checks if audio playback or buffering is currently active for [surah, ayah].
  bool isAyahAudioActive(int surah, int ayah) =>
      isAudioActive && _audioSurah == surah && _audioAyah == ayah;

  /// Checks if audio playback is currently playing for [surah, ayah].
  bool isAyahAudioPlaying(int surah, int ayah) =>
      _isAudioPlaying && _audioSurah == surah && _audioAyah == ayah;

  /// Checks if audio playback is currently buffering for [surah, ayah].
  bool isAyahAudioBuffering(int surah, int ayah) =>
      _isAudioBuffering && _audioSurah == surah && _audioAyah == ayah;

  /// The active recitation or audio lead word index (0-based in active ayah).
  int? get activeWordIndex {
    if (_isRemoteReciting) return _remoteActiveWord;
    if (isAudioActive) return _audioWordIndex;
    return null;
  }

  /// The active coordinate (surah, ayah) driving playback or recitation.
  ///
  /// Pure controller truth: the mirrored coordinate, nothing else. Audio has
  /// no separate branch — applyAudioProgress mirrors the playing verse into
  /// targetSurah/activeAyah in the same event that makes isAudioActive true.
  (int surah, int ayah)? get activeAyahCoordinate {
    if (activeAyah.value != null && targetSurah != 0) {
      return (targetSurah, activeAyah.value!);
    }
    return null;
  }

  /// Direct access to the highlight store.
  HighlightStore get highlightStore => _store;

  @override
  int get targetSurah {
    // Single coordinate: every source (manual selection, ASR, audio playback,
    // Maglis packets) mirrors into _manualTargetSurah at its merge point, so
    // there is nothing to disambiguate here.
    if (_manualTargetSurah != 0) {
      return _manualTargetSurah;
    }
    return super.targetSurah;
  }

  /// Optional hook for reactive reading position persistence without circular state imports.
  static void Function(int surah, int ayah)? onAutoSavePosition;

  @override
  Future<void> setTargetSurah(
    int surah, {
    bool preserveOtherSurahStates = false,
    bool clearTargetSurah = true,
  }) async {
    _manualTargetSurah = surah;
    if (!preserveOtherSurahStates) {
      _clearTentativeMetadata(
          (key) => QuranCoordinate.unpackWordKey(key).$1 != surah);
      _store.clearAllExceptSurah(surah);
    }
    if (clearTargetSurah) {
      _clearTentativeMetadata(
          (key) => QuranCoordinate.unpackWordKey(key).$1 == surah);
      _store.clearSurah(surah);
    }
    // Merge window: the package writes transient coordinates mid-merge;
    // views must not follow until the merge's final write lands.
    _beginRetarget();
    try {
      await super.setTargetSurah(
        surah,
        preserveOtherSurahStates: preserveOtherSurahStates,
        clearTargetSurah: clearTargetSurah,
      );
    } finally {
      _endRetarget();
    }
  }

  @override
  Future<bool> reanchorLive(int surah, int ayah,
      {bool Function()? stillActive, int wordOffset = 0}) async {
    _beginRetarget();
    try {
      final ok = await super.reanchorLive(surah, ayah,
          stillActive: stillActive, wordOffset: wordOffset);
      if (ok) {
        // Words up to the matched offset were just read: mark them so
        // the lead cursor sits at the reader's actual position.
        final verse = repository.getVerse(surah, ayah);
        if (verse != null) {
          final upto = wordOffset.clamp(0, verse.uthmaniWords.length);
          for (int w = 0; w < upto; w++) {
            _store.markGreen(surah, ayah, w);
          }
        }
        _manualTargetSurah = surah;
        _lastIngestedCoordinate = null;
        onAutoSavePosition?.call(surah, ayah);
      }
      return ok;
    } finally {
      _endRetarget();
    }
  }

  static final Map<int, ({int ayah, int lastUthmaniWordIndex})>
      _surahLastWordCache = {};

  /// Checks whether all words in [surah] have been completed or read.
  bool isSurahFinished(int surah) {
    if (!QuranMetadata.isValidSurah(surah)) return false;
    final lastWord = _surahLastWordCache.putIfAbsent(surah, () {
      final totalAyahs = QuranMetadata.getAyahCount(surah);
      if (totalAyahs <= 0) return (ayah: -1, lastUthmaniWordIndex: -1);
      final lastVerse = repository.getVerse(surah, totalAyahs);
      if (lastVerse == null || lastVerse.uthmaniWords.isEmpty) {
        return (ayah: totalAyahs, lastUthmaniWordIndex: 0);
      }
      return (
        ayah: totalAyahs,
        lastUthmaniWordIndex: lastVerse.uthmaniWords.length - 1,
      );
    });
    if (lastWord.ayah < 0) return false;
    return completedAyahsFor(surah).contains(lastWord.ayah) ||
        isWordRead(lastWord.ayah, lastWord.lastUthmaniWordIndex, surah: surah);
  }

  /// Hook called when a continuous recitation boundary transitions to the next Surah.
  void Function(int nextSurah, int nextAyah)? onSurahAutoAdvanced;

  /// Advances to next Surah in sequence, preserving previous Surah highlights for continuous reading.
  Future<bool> advanceToNextSurah(
      {int? nextSurah, bool isRecording = false}) async {
    final int next = nextSurah ?? (targetSurah + 1);
    if (!QuranMetadata.isValidSurah(next)) return false;

    await setTargetSurah(
      next,
      preserveOtherSurahStates: true,
      clearTargetSurah: false,
    );
    setManualAyah(next, 1);
    if (isRecording) {
      startRecordingSession();
    }
    onSurahAutoAdvanced?.call(next, 1);
    return true;
  }

  /// Extracts word classification lists (green, yellow, red, wordErrors) for an ayah.
  /// Used for network sync (Maglis) and evaluation snapshots.
  ({
    List<int> greenWords,
    List<int> yellowWords,
    List<int> redWords,
    Map<int, List<rq.ReciterError>>? wordErrors,
  }) extractAyahWordClassification(int surah, int ayah, int wordCount) {
    _ingestAyah(surah, ayah);

    final greenWords = <int>[];
    final yellowWords = <int>[];
    final redWords = <int>[];
    Map<int, List<rq.ReciterError>>? wordErrors;
    for (int w0 = 0; w0 < wordCount; w0++) {
      final st = _store.getWordStatus(surah, ayah, w0);
      if (st == 1) {
        greenWords.add(w0);
      } else if (st == 2) {
        yellowWords.add(w0);
        final errs = _store.errorsFor(surah, ayah, w0);
        if (errs != null && errs.isNotEmpty) {
          (wordErrors ??= {})[w0] = errs;
        }
      } else if (st == 3) {
        redWords.add(w0);
      }
    }

    return (
      greenWords: greenWords,
      yellowWords: yellowWords,
      redWords: redWords,
      wordErrors: wordErrors,
    );
  }

  @override
  void setManualAyah(int surah, int ayah) {
    // Local fields are the authoritative coordinate for every reader from
    // this moment on; a manual selection also takes the coordinate away from
    // any running audio playback.
    _manualTargetSurah = surah;
    activeAyah.value = ayah;
    _audioSurah = null;
    _audioAyah = null;
    _audioWordIndex = null;
    _isAudioPlaying = false;
    _isAudioBuffering = false;
    _isAudioPaused = false;
    onAutoSavePosition?.call(surah, ayah);
    AppState.instance.saveLastPosition(surah, ayah);

    if (super.targetSurah == surah) {
      super.setManualAyah(surah, ayah);
    } else {
      // The engine needs its target surah loaded before it can accept the
      // ayah. Only apply if this selection is still the newest event — a
      // rapid re-selection must never let a stale engine write land.
      // Merge window open until the merge's final write lands (or a newer
      // selection replaces it): the view must not follow the package's
      // transient coordinate writes in between.
      _beginRetarget();
      super
          .setTargetSurah(
            surah,
            preserveOtherSurahStates: true,
            clearTargetSurah: false,
          )
          .then((_) {
            if (_manualTargetSurah == surah) {
              super.setManualAyah(surah, ayah);
            }
          })
          .catchError((_) {})
          .whenComplete(_endRetarget);
    }

    globalRevision.value++;
    notifyListeners();
  }

  @override
  rq.VerseMatch? get currentMatchedVerse {
    // The mirrored coordinate IS the matched verse for every source (manual
    // selection, ASR anchor, audio playback, Maglis packets). Pure coordinate
    // read — no fallback into the package.
    if (_manualTargetSurah != 0 && activeAyah.value != null) {
      final v = repository.getVerse(_manualTargetSurah, activeAyah.value!);
      if (v != null) {
        return rq.VerseMatch(verse: v, score: 1.0);
      }
    }
    return null;
  }

  // ── Word Status Queries (pure store reads) ──
  //
  // The package's verdicts arrive through _ingestEngineState and live in the
  // store from then on; audio playback and Maglis packets write the same
  // store at their ingestion points. Every query below — the paint path
  // included — is a single O(1) lookup. No source is ever consulted at read
  // time: package → controller → view, one direction.

  @override
  bool isWordGreen(int ayah, int wordIndex, {int? surah}) =>
      _store.isGreen(surah ?? targetSurah, ayah, wordIndex);

  @override
  bool isWordYellow(int ayah, int wordIndex, {int? surah}) =>
      _store.isYellow(surah ?? targetSurah, ayah, wordIndex);

  @override
  bool isWordRed(int ayah, int wordIndex, {int? surah}) =>
      _store.isRed(surah ?? targetSurah, ayah, wordIndex);

  @override
  bool isWordNeutral(int ayah, int wordIndex, {int? surah}) =>
      _store.isNeutral(surah ?? targetSurah, ayah, wordIndex);

  /// Whether the word carries any recitation state (green/yellow/red/neutral),
  /// or a held/painted tentative amber verdict: the reader has passed
  /// it either way, so the cursor must not park on it.
  bool isWordRead(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? targetSurah;
    if (_store.isRead(s, ayah, wordIndex)) return true;
    final key = QuranCoordinate.packWordKey(s, ayah, wordIndex);
    return _uncertainWords.contains(key) || _heldUncertainKeys.contains(key);
  }

  /// Numeric status representation for high-speed rendering:
  /// 1: Green (Correct)
  /// 2: Yellow (Tajweed Rule / Warning)
  /// 3: Red (Mispronounced)
  /// 4: Neutral (Spoken/Passed)
  /// null: Unread
  int? getWordStatus(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? targetSurah;
    final st = _store.getWordStatus(s, ayah, wordIndex);
    if (st > 0) return st;
    return _uncertainWords
            .contains(QuranCoordinate.packWordKey(s, ayah, wordIndex))
        ? 5
        : null;
  }

  @override
  List<rq.ReciterError>? getWordErrors(int ayah, int wordIndex, {int? surah}) {
    final s = surah ?? targetSurah;
    final list = _store.errorsFor(s, ayah, wordIndex);
    if (list == null || list.isEmpty) return null;
    return list.map((e) => hydrateRemoteError(s, ayah, wordIndex, e)).toList();
  }

  @override
  Set<int> completedAyahsFor(int surah) => _store.completedAyahsFor(surah);

  /// O(1) check: the store's per-ayah highlight count. All verdicts are
  /// saved at their ingestion point, so there is nothing to scan.
  bool hasAyahHighlights(int surah, int ayah) =>
      _store.hasAyahHighlights(surah, ayah) ||
      _uncertainWords.any((key) {
        final coordinate = QuranCoordinate.unpackWordKey(key);
        return coordinate.$1 == surah && coordinate.$2 == ayah;
      });

  // ── Remote Maglis Recitation Ingestion ──

  /// Ingests remote recitation updates received over WebRTC/relay,
  /// seamlessly updating the highlight store and notifying UI listeners.
  void applyRemoteRecitation({
    required int surah,
    required int ayah,
    int? activeWord,
    List<int> greenWords = const [],
    List<int> yellowWords = const [],
    List<int> redWords = const [],
    Map<int, List<rq.ReciterError>>? errors,
    Map<String, int>? cumulative,
    bool isReciting = true,
  }) {
    bool changed = false;

    if (!isReciting) {
      // Explicit stop (reciter ended, floor released, session left): the
      // remote state goes away. A stop packet never claims the coordinate.
      final bool recitingChanged = _isRemoteReciting;
      _isRemoteReciting = false;
      _remoteActiveWord = null;
      changed = recitingChanged;
    } else if (activeWord == null) {
      // A reciting packet that carries no lead position: the sender's recap
      // of a verse whose verdicts are final (the host always sends these with
      // no active word, and a live packet always carries the lead while
      // recording). Absent data is not an explicit clear — merge the word
      // verdicts into the store and touch nothing else: the coordinate and
      // the lead stay exactly where the last lead-carrying packet put them.
      // Claiming this packet's position used to flicker the peer's highlight
      // backward for a frame on every ayah advance.
      if (_mergeRemoteVerdicts(
        surah: surah,
        ayah: ayah,
        greenWords: greenWords,
        yellowWords: yellowWords,
        redWords: redWords,
        errors: errors,
        cumulative: cumulative,
      )) {
        changed = true;
      }
      if (!_isRemoteReciting) {
        _isRemoteReciting = true;
        changed = true;
      }
    } else {
      final bool recitingChanged = !_isRemoteReciting;
      final bool surahChanged = _remoteTargetSurah != surah;
      final bool wordChanged = _remoteActiveWord != activeWord;

      _isRemoteReciting = true;
      _remoteTargetSurah = surah;
      _remoteActiveWord = activeWord;
      changed = recitingChanged || surahChanged || wordChanged;

      // Mirror the remote verse into the base coordinate: every recitation
      // source ends up in targetSurah + activeAyah, so all readers follow
      // one unified coordinate.
      if (_manualTargetSurah != surah) {
        _manualTargetSurah = surah;
        changed = true;
      }
      // Merge verdicts into store BEFORE advancing activeAyah so synchronous coordinate
      // listeners (such as _onActiveAyahChanged -> _syncVisuals) read up-to-date verdicts
      // and immediately unmask recited words in Hide Mode.
      if (_mergeRemoteVerdicts(
        surah: surah,
        ayah: ayah,
        greenWords: greenWords,
        yellowWords: yellowWords,
        redWords: redWords,
        errors: errors,
        cumulative: cumulative,
      )) {
        changed = true;
      }
      if (activeAyah.value != ayah) {
        activeAyah.value = ayah;
        changed = true;
      }
    }

    if (changed) {
      if (_isAudioPlaying && _audioSurah != null && _audioAyah != null) {
        onAutoSavePosition?.call(_audioSurah!, _audioAyah!);
      }
      globalRevision.value++;
      notifyListeners();
    }
  }

  /// Merges remote word verdicts (cumulative history + live words of the
  /// current verse) into the highlight store. Pure store work — no coordinate
  /// or state writes — shared by flush and normal remote packets.
  bool _mergeRemoteVerdicts({
    required int surah,
    required int ayah,
    required List<int> greenWords,
    required List<int> yellowWords,
    required List<int> redWords,
    required Map<int, List<rq.ReciterError>>? errors,
    required Map<String, int>? cumulative,
  }) {
    bool changed = false;

    if (cumulative != null && cumulative.isNotEmpty) {
      cumulative.forEach((k, v) {
        if (v < 1 || v > 3) return;
        final parsed = int.tryParse(k, radix: 16);
        if (parsed != null) {
          final (s, a, w) = QuranCoordinate.unpackWordKey(parsed);
          if (v == 1) {
            _store.markGreen(s, a, w);
          } else if (v == 2) {
            _store.markYellow(s, a, w);
          } else if (v == 3) {
            _store.markRed(s, a, w);
          }
          changed = true;
        } else if (k.contains('_')) {
          final parts = k.split('_');
          if (parts.length == 3) {
            final s = int.tryParse(parts[0]);
            final a = int.tryParse(parts[1]);
            final w = int.tryParse(parts[2]);
            if (s != null && a != null && w != null) {
              if (v == 1) {
                _store.markGreen(s, a, w);
              } else if (v == 2) {
                _store.markYellow(s, a, w);
              } else if (v == 3) {
                _store.markRed(s, a, w);
              }
              changed = true;
            }
          }
        }
      });
    }

    for (final w in greenWords) {
      _store.markGreen(surah, ayah, w);
      changed = true;
    }
    for (final w in yellowWords) {
      final errList = errors?[w];
      final hydratedList = errList != null
          ? errList.map((e) => hydrateRemoteError(surah, ayah, w, e)).toList()
          : null;
      _store.markYellow(surah, ayah, w, hydratedList);
      changed = true;
    }
    for (final w in redWords) {
      _store.markRed(surah, ayah, w);
      changed = true;
    }

    return changed;
  }

  /// Hydrates a lightweight [rq.ReciterError] into a complete model with
  /// canonical Tajweed rule metadata and guidance derived locally from [repository].
  /// canonical Tajweed rule metadata and guidance derived locally from [repository].
  rq.ReciterError hydrateRemoteError(
    int surah,
    int ayah,
    int wordIndex,
    rq.ReciterError e,
  ) {
    if (e.expectedRule != null && e.durationStatus != null) return e;

    rq.TajweedRule? rule = e.expectedRule;
    rq.TajweedDurationStatus? durStatus = e.durationStatus;

    if (e.errorType == rq.ErrorCategory.tajweed) {
      if (rule == null) {
        final verse = repository.getVerse(surah, ayah);
        if (verse != null &&
            wordIndex >= 0 &&
            wordIndex < verse.wordRules.length) {
          final rules = verse.wordRules[wordIndex];
          if (rules.isNotEmpty) {
            final rq.WordTajweedRule matchedRule = rules.firstWhere(
              (r) => r.goldenLen == e.expectedPh.length,
              orElse: () => rules.first,
            );
            rule = instantiateTajweedRule(matchedRule, config);
          }
        }
      }

      if (durStatus == null) {
        if (e.expectedPh.length > e.predictedPh.length ||
            e.predictedPh.isEmpty) {
          durStatus = rq.TajweedDurationStatus.underheld;
        } else if (e.predictedPh.length > e.expectedPh.length) {
          durStatus = rq.TajweedDurationStatus.overheld;
        } else {
          durStatus = rq.TajweedDurationStatus.underheld;
        }
      }
    }

    return rq.ReciterError(
      errorType: e.errorType,
      speechErrorType: e.speechErrorType,
      durationStatus: durStatus,
      expectedPh: e.expectedPh,
      predictedPh: e.predictedPh,
      expectedRule: rule,
    );
  }

  /// Instantiates a canonical [rq.TajweedRule] from a dataset [rq.WordTajweedRule]
  /// matching the exact rule mapping used inside the `recite_quran` engine.
  static rq.TajweedRule instantiateTajweedRule(
    rq.WordTajweedRule wRule, [
    rq.TrackerConfig config = const rq.TrackerConfig(),
  ]) {
    final speed = config.recitationSpeed;
    switch (wRule.ruleId) {
      case 1:
        return const rq.NormalMaddRule();
      case 2:
        return rq.MonfaselMaddRule(speed.monfaselMaddHarakat);
      case 3:
        return rq.MottaselMaddRule(speed.mottaselMaddHarakat);
      case 4:
        return rq.MottaselMaddPauseRule(speed.mottaselMaddPauseHarakat);
      case 5:
        return rq.AaredMaddRule(speed.aaredMaddHarakat);
      case 6:
        return const rq.LazemMaddRule();
      case 7:
        return rq.LeenMaddRule(speed.leenMaddHarakat);
      case 9:
        return const rq.ShaddahRule();
      case 10:
        return rq.MushaddadGhunnahRule.withNames(
          nameAr: wRule.nameAr,
          nameEn: wRule.nameEn,
        );
      default:
        return rq.MaddRule(
          name: rq.LangName(ar: wRule.nameAr, en: wRule.nameEn),
          goldenLen: wRule.goldenLen,
        );
    }
  }

  /// Sets whether remote recitation is active (e.g. on floor release or peer leave).
  void setRemoteReciting(bool isReciting) {
    if (_isRemoteReciting != isReciting) {
      _isRemoteReciting = isReciting;
      if (!isReciting) {
        _remoteActiveWord = null;
      }
      globalRevision.value++;
      notifyListeners();
    }
  }

  // ── Audio Playback Ingestion ──

  /// Ingests audio playback state updates from the audio player.
  void applyAudioProgress({
    int? surah,
    int? ayah,
    int? wordIndex,
    bool? isPlaying,
    bool? isBuffering,
    bool? isPaused,
  }) {
    // If playback completely stopped or was reset to idle:
    if (isPlaying == false &&
        isBuffering == false &&
        isPaused != true &&
        surah == null &&
        ayah == null) {
      clearAudio();
      return;
    }

    bool changed = false;

    if (_audioSurah != surah) {
      _audioSurah = surah;
      changed = true;
    }
    if (_audioAyah != ayah) {
      _audioAyah = ayah;
      changed = true;
    }
    if (_audioWordIndex != wordIndex) {
      _audioWordIndex = wordIndex;
      changed = true;
    }
    if (isPlaying != null && _isAudioPlaying != isPlaying) {
      _isAudioPlaying = isPlaying;
      changed = true;
    }
    if (isBuffering != null && _isAudioBuffering != isBuffering) {
      _isAudioBuffering = isBuffering;
      changed = true;
    }
    if (isPaused != null && _isAudioPaused != isPaused) {
      _isAudioPaused = isPaused;
      changed = true;
    }

    // Align base controller targetSurah and activeAyah with audio playback verse only when actively playing/buffering
    // AND NOT when a remote peer is reciting (so local audio playback/auditioning never hijacks the remote reciter's coordinate).
    if (!_isRemoteReciting &&
        (_isAudioPlaying || _isAudioBuffering) &&
        surah != null &&
        surah != 0) {
      if (_manualTargetSurah != surah) {
        _manualTargetSurah = surah;
        changed = true;
      }
      if (ayah != null && ayah != 0 && activeAyah.value != ayah) {
        activeAyah.value = ayah;
        changed = true;
      }
    }

    if (changed) {
      if (!_isRemoteReciting &&
          (_isAudioPlaying || _isAudioBuffering) &&
          _audioSurah != null &&
          _audioAyah != null) {
        onAutoSavePosition?.call(_audioSurah!, _audioAyah!);
        AppState.instance.saveLastPosition(_audioSurah!, _audioAyah!);
      }
      globalRevision.value++;
      notifyListeners();
    }
  }

  /// Clears audio playback state when audio stops.
  void clearAudio() {
    if (_audioSurah != null ||
        _audioAyah != null ||
        _audioWordIndex != null ||
        _isAudioPlaying ||
        _isAudioBuffering ||
        _isAudioPaused) {
      _audioSurah = null;
      _audioAyah = null;
      _audioWordIndex = null;
      _isAudioPlaying = false;
      _isAudioBuffering = false;
      _isAudioPaused = false;
      globalRevision.value++;
      notifyListeners();
    }
  }

  // ── Clearing & Synchronization ──

  @override
  void clearHighlightsFromAyah(int startAyah, {int? surah}) {
    final s = surah ?? targetSurah;
    _clearTentativeMetadata((key) {
      final c = QuranCoordinate.unpackWordKey(key);
      return c.$1 == s && c.$2 >= startAyah;
    });
    _store.clearSurahFromAyah(s, startAyah);
    super.clearHighlightsFromAyah(startAyah);
    globalRevision.value++;
    notifyListeners();
  }

  @override
  void clearHighlightsForSurah(int surah) {
    _clearTentativeMetadata(
        (key) => QuranCoordinate.unpackWordKey(key).$1 == surah);
    _store.clearSurah(surah);
    super.clearHighlightsForSurah(surah);
    globalRevision.value++;
    notifyListeners();
  }

  /// Clears highlights from [startAyah] onwards in [surah], and clears all highlights
  /// in subsequent Surahs ([surah] + 1 .. 114). Prior verses and Surahs are strictly preserved.
  void clearHighlightsForwardFrom(int surah, int startAyah) {
    clearHighlightsFromAyah(startAyah, surah: surah);
    for (int s = surah + 1; s <= QuranMetadata.maxSurah; s++) {
      clearHighlightsForSurah(s);
    }
  }

  // ── Quran Presentation Queries ──

  /// Returns the 0-based lead ("waited") word index — the one word the
  /// reciter is about to say, rendered as the anticipatory cursor:
  /// - audio playback: the player's word cursor
  /// - remote Maglis session: the peer's active word (plain source priority,
  ///   not special handling — packets merge through the same store)
  /// - live local ASR while recording: the first not-yet-read word
  ///
  /// The lead word only exists inside the live coordinate; everything outside
  /// it renders from the store's green/red/yellow states alone.
  int? getLeadWordIndex({
    required int surah,
    required int ayah,
    required int totalWords,
    bool isRecording = false,
  }) {
    if (activeAyah.value != ayah ||
        (targetSurah != 0 && targetSurah != surah)) {
      return null;
    }
    if (isRemoteReciting) return activeWordIndex;
    if (isAudioActive) return audioWordIndex;
    if (isRecording) {
      // Cursor sits after the furthest read word: an uncertain/amber word
      // behind matched following words can never hold the cursor back.
      int lastRead = -1;
      for (int i = 0; i < totalWords; i++) {
        if (isWordRead(ayah, i, surah: surah)) lastRead = i;
      }
      for (int i = lastRead + 1; i < totalWords; i++) {
        if (!isWordRead(ayah, i, surah: surah) &&
            getWordStatus(ayah, i, surah: surah) != 5) {
          return i;
        }
      }
      // Cursor must never disappear while recording: if every word is
      // read/uncertain, park it on the last word until the coordinate
      // advances to the next ayah.
      if (totalWords > 0) return totalWords - 1;
    }
    return null;
  }

  /// Determines if an Ayah is actively selected, reciting, or playing audio.
  /// Pure coordinate check: every source mirrors into the coordinate, so
  /// there is nothing else to consult.
  bool isAyahActive(int surah, int ayah) =>
      activeAyah.value == ayah && targetSurah == surah;

  /// The single coordinate every recitation source currently drives.
  ///
  /// Audio progress and Maglis packets are mirrored into
  /// [targetSurah]/[activeAyah] by their merge points — the same fields live
  /// local ASR writes — so any host that renders pages follows this one pair
  /// to stay in sync through ayahs, pages and surahs. Surah 0 means no
  /// coordinate exists yet (fresh app, nothing selected or recited).
  (int surah, int? ayah) get recitationCoordinate {
    if (targetSurah != 0) return (targetSurah, activeAyah.value);
    return (AppState.instance.lastSurah, activeAyah.value);
  }

  @override
  void clearHighlights() {
    for (final t in _pendingUncertain.values) {
      t.cancel();
    }
    _pendingUncertain.clear();
    _uncertainWords.clear();
    _pauseHintKeys.clear();
    _errorLetters.clear();
    _mistakes.clear();
    _store.clearAll();
    _remoteActiveWord = null;
    _manualTargetSurah = 0;
    super.clearHighlights();
    globalRevision.value++;
    notifyListeners();
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Quran Highlight Palette & Styling
// ─────────────────────────────────────────────────────────────────────────────

/// Unified Quran Highlight Palette.
/// Centralizes all recitation highlight and cursor shades, borders, and opacities
/// ensuring identical visual fidelity across Mushaf Vector Canvas and Verse List Row viewports.
class QuranHighlightPalette {
  final Color greenBand;
  final Color yellowBand;
  final Color redBand;
  final Color leadWordBand;
  final Color activeAyahBorder;
  final Color activeAyahBand;

  const QuranHighlightPalette({
    required this.greenBand,
    required this.yellowBand,
    required this.redBand,
    required this.leadWordBand,
    required this.activeAyahBorder,
    required this.activeAyahBand,
  });

  /// Derives consistent, serene highlight shades from the active app theme.
  ///
  /// Memoized: this is called from the paint path, which can run at animation
  /// frequency (e.g. the audio-buffering spinner ticks repaint the page). Colors
  /// are immutable values, so a change in theme always produces a changed value
  /// in the signature — only a real theme change allocates a new palette.
  factory QuranHighlightPalette.fromTheme({
    required ThemeColors colors,
    required bool isDark,
  }) {
    final sig = Object.hash(colors.green, colors.warning, colors.red,
        colors.wordHighlight, colors.gold, isDark);
    if (_memoSig == sig) return _memoPalette!;
    final palette = QuranHighlightPalette(
      greenBand: colors.green.withValues(alpha: isDark ? 0.18 : 0.14),
      yellowBand: colors.warning.withValues(
          alpha: isDark
              ? 0.18
              : 0.20), // 0.14→0.20: amber on warm linen at 14% was near-invisible
      redBand: colors.red.withValues(alpha: isDark ? 0.18 : 0.14),
      leadWordBand:
          colors.wordHighlight.withValues(alpha: isDark ? 0.20 : 0.18),
      activeAyahBorder: colors.gold.withValues(alpha: isDark ? 0.45 : 0.35),
      // Soft yellow wash over the current ayah, like a printed-mushaf
      // highlighter; same gold semantics, just visible on ivory paper.
      activeAyahBand: isDark
          ? const Color(0xFFE3C565).withValues(alpha: 0.20)
          : const Color(0xFFF2C94C).withValues(alpha: 0.30),
    );
    _memoSig = sig;
    return _memoPalette = palette;
  }

  /// Identity of the theme the memoized palette was built from.
  static int? _memoSig;
  static QuranHighlightPalette? _memoPalette;

  /// Resolves the band color for a numeric word highlight state:
  /// 1: Green (Correct)
  /// 2: Yellow (Tajweed Warning)
  /// 3: Red (Mispronounced/Skipped)
  /// isLead: Active anticipatory cursor (Word N+1)
  Color bandForState(int state, {bool isLead = false}) {
    if (isLead) return leadWordBand;
    if (state == 1) return greenBand;
    if (state == 2) return yellowBand;
    if (state == 3) return redBand;
    return Colors.transparent;
  }
}

/// Contiguous word highlight span model.
/// Standardizes ribbon and pill grouping across both Mushaf Vector and Verse List views.
class WordHighlightSpan {
  final int state;
  final int startWord;
  final int endWord;
  final bool isLead;

  const WordHighlightSpan({
    required this.state,
    required this.startWord,
    required this.endWord,
    this.isLead = false,
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// Quran Domain Metadata & Arithmetic (Consolidated from quran_metadata.dart)
// ─────────────────────────────────────────────────────────────────────────────

/// Canonical Quran Metadata & Navigation arithmetic.
abstract final class QuranMetadata {
  static const int minSurah = 1;
  static const int maxSurah = 114;
  static const int minPage = 1;
  static const int maxPage = 604;

  /// Checks if [surah] is in the valid 1..114 range.
  static bool isValidSurah(int surah) => surah >= minSurah && surah <= maxSurah;

  /// Checks if [page] is in the valid 1..604 Mushaf page range.
  static bool isValidPage(int page) => page >= minPage && page <= maxPage;

  /// Clamps [surah] to the valid 1..114 range.
  static int clampSurah(int surah) => surah.clamp(minSurah, maxSurah);

  /// Clamps [page] to the valid 1..604 range.
  static int clampPage(int page) => page.clamp(minPage, maxPage);

  /// Formats the canonical 3-digit QVP page asset filename (e.g. '001.qvp').
  static String formatPageKey(int page) =>
      '${page.toString().padLeft(3, '0')}.qvp';

  /// Canonical Ayah count for Surahs 1 to 114.
  static const List<int> surahAyahCounts = [
    7,
    286,
    200,
    176,
    120,
    165,
    206,
    75,
    129,
    109,
    123,
    111,
    43,
    52,
    99,
    128,
    111,
    110,
    98,
    135,
    112,
    78,
    118,
    64,
    77,
    227,
    93,
    88,
    69,
    60,
    34,
    30,
    73,
    54,
    45,
    83,
    182,
    88,
    75,
    85,
    54,
    53,
    89,
    59,
    37,
    35,
    38,
    29,
    18,
    45,
    60,
    49,
    62,
    55,
    78,
    96,
    29,
    22,
    24,
    13,
    14,
    11,
    11,
    18,
    12,
    12,
    30,
    52,
    52,
    44,
    28,
    28,
    20,
    56,
    40,
    31,
    50,
    40,
    46,
    42,
    29,
    19,
    36,
    25,
    22,
    17,
    19,
    26,
    30,
    20,
    15,
    21,
    11,
    8,
    8,
    19,
    5,
    8,
    8,
    11,
    11,
    8,
    3,
    9,
    5,
    4,
    7,
    3,
    6,
    3,
    5,
    4,
    5,
    6
  ];

  /// Returns total Ayahs for [surah], or 0 if out of range.
  static int getAyahCount(int surah) {
    if (surah >= 1 && surah <= 114) {
      return surahAyahCounts[surah - 1];
    }
    return 0;
  }

  /// Checks if [surah] and [ayah] constitute a valid Quranic coordinate.
  static bool isValidAyah(int surah, int ayah) {
    if (!isValidSurah(surah)) return false;
    final max = surahAyahCounts[surah - 1];
    return ayah >= 1 && ayah <= max;
  }

  /// Checks if [ayah] is the final Ayah in [surah].
  static bool isLastAyahInSurah(int surah, int ayah) {
    if (!isValidSurah(surah)) return false;
    return ayah == surahAyahCounts[surah - 1];
  }

  /// Computes the subsequent Ayah across Surah boundaries, or null if end of Quran.
  static (int surah, int ayah)? getNextAyah(int surah, int ayah) {
    if (!isValidSurah(surah)) return null;
    final max = surahAyahCounts[surah - 1];
    if (ayah < max) {
      return (surah, ayah + 1);
    } else if (surah < 114) {
      return (surah + 1, 1);
    }
    return null;
  }

  /// Computes the previous Ayah across Surah boundaries, or null if beginning of Quran.
  static (int surah, int ayah)? getPreviousAyah(int surah, int ayah) {
    if (!isValidSurah(surah)) return null;
    if (ayah > 1) {
      return (surah, ayah - 1);
    } else if (surah > 1) {
      final prevSurah = surah - 1;
      return (prevSurah, surahAyahCounts[prevSurah - 1]);
    }
    return null;
  }

  /// Canonical 114 Surah names in Arabic.
  static const List<String> surahNamesAr = [
    'الفاتحة',
    'البقرة',
    'آل عمران',
    'النساء',
    'المائدة',
    'الأنعام',
    'الأعراف',
    'الأنفال',
    'التوبة',
    'يونس',
    'هود',
    'يوسف',
    'الرعد',
    'إبراهيم',
    'الحجر',
    'النحل',
    'الإسراء',
    'الكهف',
    'مريم',
    'طه',
    'الأنبياء',
    'الحج',
    'المؤمنون',
    'النور',
    'الفرقان',
    'الشعراء',
    'النمل',
    'القصص',
    'العنكبوت',
    'الروم',
    'لقمان',
    'السجدة',
    'الأحزاب',
    'سبأ',
    'فاطر',
    'يس',
    'الصافات',
    'ص',
    'الزمر',
    'غافر',
    'فصلت',
    'الشورى',
    'الزخرف',
    'الدخان',
    'الجاثية',
    'الأحقاف',
    'محمد',
    'الفتح',
    'الحجرات',
    'ق',
    'الذاريات',
    'الطور',
    'النجم',
    'القمر',
    'الرحمن',
    'الواقعة',
    'الحديد',
    'المجادلة',
    'الحشر',
    'الممتحنة',
    'الصف',
    'الجمعة',
    'المنافقون',
    'التغابن',
    'الطلاق',
    'التحريم',
    'الملك',
    'القلم',
    'الحاقة',
    'المعارج',
    'نوح',
    'الجن',
    'المزمل',
    'المدثر',
    'القيامة',
    'الإنسان',
    'المرسلات',
    'النبأ',
    'النازعات',
    'عبس',
    'التكوير',
    'الانفطار',
    'المطففين',
    'الانشقاق',
    'البروج',
    'الطارق',
    'الأعلى',
    'الغاشية',
    'الفجر',
    'البلد',
    'الشمس',
    'الليل',
    'الضحى',
    'الشرح',
    'التين',
    'العلق',
    'القدر',
    'البينة',
    'الزلزلة',
    'العاديات',
    'القارعة',
    'التكاثر',
    'العصر',
    'الهمزة',
    'الفيل',
    'قريش',
    'الماعون',
    'الكوثر',
    'الكافرون',
    'النصر',
    'المسد',
    'الإخلاص',
    'الفلق',
    'الناس'
  ];

  /// Returns canonical Arabic Surah name (e.g. 'الفاتحة').
  static String getSurahNameArabic(int surah) {
    if (surah >= 1 && surah <= 114) {
      return surahNamesAr[surah - 1];
    }
    return '';
  }
}

/// Dedicated high-performance typography formatter for Eastern Arabic numbers and Quran text.
abstract final class QuranTypography {
  /// Canonical Uthmani Hafs Smart Quranic font family for Quran words.
  static const String quranWordsFont = 'HafsSmart';

  /// Aliases for backward compatibility and naming flexibility.
  static const String Quranwordsfont = quranWordsFont;
  static const String quranFontFamily = quranWordsFont;

  /// Standard app UI font family.
  static const String uiFontFamily = 'cairo';

  static final List<String> _arabicDigitsCache =
      List<String>.generate(650, (i) {
    const digits = ['٠', '١', '٢', '٣', '٤', '٥', '٦', '٧', '٨', '٩'];
    return i.toString().split('').map((e) => digits[int.parse(e)]).join('');
  });

  /// Converts an integer, double, or numeric string to Eastern Arabic numeral glyphs (e.g. 1 -> '١', '1.5' -> '١.٥').
  static String toArabicDigits(Object value) {
    if (value is int && value >= 0 && value < _arabicDigitsCache.length) {
      return _arabicDigitsCache[value];
    }
    const digits = ['٠', '١', '٢', '٣', '٤', '٥', '٦', '٧', '٨', '٩'];
    final s = value.toString();
    final buffer = StringBuffer();
    for (int i = 0; i < s.length; i++) {
      final code = s.codeUnitAt(i);
      if (code >= 48 && code <= 57) {
        buffer.write(digits[code - 48]);
      } else {
        buffer.writeCharCode(code);
      }
    }
    return buffer.toString();
  }

  /// Converts any Eastern Arabic numeral glyphs (٠-٩) in [input] to standard ASCII digits (0-9).
  static String toWesternDigits(String input) {
    const eastern = ['٠', '١', '٢', '٣', '٤', '٥', '٦', '٧', '٨', '٩'];
    String result = input;
    for (int i = 0; i < 10; i++) {
      result = result.replaceAll(eastern[i], i.toString());
    }
    return result;
  }

  /// Formats an input digit string according to locale:
  /// converts to Eastern Arabic digits (٠-٩) if [isArabic] is true, otherwise standard ASCII.
  static String formatDigits(String input, {required bool isArabic}) {
    if (input.isEmpty) return input;
    final normalized = toWesternDigits(input);
    if (!isArabic) return normalized;
    const digits = ['٠', '١', '٢', '٣', '٤', '٥', '٦', '٧', '٨', '٩'];
    return normalized.split('').map((char) {
      final n = int.tryParse(char);
      return n != null ? digits[n] : char;
    }).join('');
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Quran Interaction Service (Consolidated from quran_interaction_service.dart)
// ─────────────────────────────────────────────────────────────────────────────

/// Centralized Quran User Interaction Service.
///
/// Handles Ayah selection, word clicks (Tajweed error dialog vs word audio audition),
/// and continuous Ayah audio playback across both Mushaf Vector and Verse List views.
abstract final class QuranInteractionService {
  /// Handles selecting/tapping an Ayah: manual selection, and persisting last position.
  static Future<void> selectAyah({
    required int surah,
    required int ayah,
    required HighlightingController controller,
    VoidCallback? onTap,
  }) async {
    // When a remote peer is actively reciting in Maglis, the client
    // cannot change or select the active ayah coordinate.
    if (controller.isRemoteReciting) {
      return;
    }
    if (controller.isAudioActive) {
      QuranAudioService.instance.stop();
      controller.clearAudio();
    }
    controller.setManualAyah(surah, ayah);
    onTap?.call();
  }

  /// Handles tapping a Quranic word:
  /// - Yellow word: always can be pressed directly and never selects the ayah,
  ///   UNLESS the user is in idle mode (not recording), where it requires ayah selection first.
  /// - Word play: always requires ayah selection first, UNLESS in a Maglis session
  ///   as the listener while another user is recording.
  static void handleWordTap({
    required BuildContext context,
    required int surah,
    required int ayah,
    required int wordIndex,
    required String wordText,
    required HighlightingController controller,
    bool isRecording = false,
    VoidCallback? onWordErrorTap,
    VoidCallback? onAyahTap,
    List<rq.ReciterError>? overrideErrors,
  }) {
    // v29: tapping a flagged (amber/red) word explains the mistake.
    final mistake = controller.mistakeFor(surah, ayah, wordIndex);
    if (mistake != null) {
      DialogService.showMistake(
        context,
        word: wordText,
        mistake: mistake,
        surah: surah,
        ayah: ayah,
        wordIndex: wordIndex,
      );
      onWordErrorTap?.call();
      return;
    }

    final bool isAlreadySelected =
        controller.targetSurah == surah && controller.activeAyah.value == ayah;

    final bool isYellow =
        controller.isWordYellow(ayah, wordIndex, surah: surah);
    final errors = overrideErrors ??
        (isYellow
            ? controller.getWordErrors(ayah, wordIndex, surah: surah)
            : null);
    final bool hasYellowError = errors != null && errors.isNotEmpty;

    // ── 1. Yellow Word ──
    // Always can be pressed and never selects the ayah, UNLESS the user is in idle mode (not recording).
    if (hasYellowError) {
      final bool isIdle = !isRecording && !controller.isRemoteReciting;
      if (isIdle && !isAlreadySelected) {
        selectAyah(
          surah: surah,
          ayah: ayah,
          controller: controller,
          onTap: onAyahTap,
        );
        return;
      }

      AppState.instance.markTajweedWordClicked();
      DialogService.showTajweedError(
        context,
        word: wordText,
        errors: errors,
        surah: surah,
        ayah: ayah,
        wordIndex: wordIndex,
      );
      onWordErrorTap?.call();
      return;
    }

    // ── 2. Word Play ──
    // Always needs ayah selection first, UNLESS in a Maglis session as the listener while another user is recording.
    final bool isRemoteListener = controller.isRemoteReciting;
    if (!isAlreadySelected && !isRemoteListener) {
      selectAyah(
        surah: surah,
        ayah: ayah,
        controller: controller,
        onTap: onAyahTap,
      );
      return;
    }

    QuranAudioService.instance.playWord(
      surah: surah,
      ayah: ayah,
      wordIndex: wordIndex,
    );
  }

  /// Long-press a mistaken word: compare your recorded voice with
  /// the sheikh's recitation of the same word.
  static void handleWordLongPress({
    required BuildContext context,
    required int surah,
    required int ayah,
    required int wordIndex,
    required String wordText,
    required HighlightingController controller,
  }) {
    final mistake = controller.mistakeFor(surah, ayah, wordIndex);
    if (mistake == null) return;
    DialogService.showMistake(
      context,
      word: wordText,
      mistake: mistake,
      surah: surah,
      ayah: ayah,
      wordIndex: wordIndex,
      compareFirst: true,
    );
  }

  /// Toggles Ayah audio playback.
  static Future<void> toggleAyahAudio({
    required int surah,
    required int ayah,
    required HighlightingController controller,
    required bool isRecording,
    VoidCallback? onTap,
    VoidCallback? onExplicitToggle,
  }) async {
    if (onExplicitToggle != null) {
      onTap?.call();
      onExplicitToggle();
    } else {
      await QuranAudioService.instance.toggleAyah(
        surah: surah,
        ayah: ayah,
        controller: controller,
        continuous: !isRecording && !controller.isRemoteReciting,
        onTap: onTap,
      );
    }
  }

  /// Resolves the word display color, handling zero-GPU blur hiding for unrecited words.
  static Color resolveWordDisplayColor({
    required int ayah,
    required int wordIndex,
    required HighlightingController controller,
    required AppState app,
    required ThemeColors colors,
    int? surah,
    bool isBlurEffective = false,
  }) {
    if (wordIndex < 0) return colors.text;
    final int s = surah ??
        (controller.targetSurah != 0
            ? controller.targetSurah
            : AppState.instance.lastSurah);

    if (isBlurEffective && !controller.isWordRead(ayah, wordIndex, surah: s)) {
      return Colors.transparent;
    }

    return colors.text;
  }
}
