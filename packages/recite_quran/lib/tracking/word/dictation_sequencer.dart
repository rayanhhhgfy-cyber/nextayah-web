import 'dart:math';

import '../../data/quran_data.dart';
import '../ayah_search/fuzzy_search.dart';
import '../tajweed/error_explainer.dart';
import 'dictation_matcher.dart';
import 'phoneme_alignment_isolate.dart';

// ═══════════════════════════════════════════════════════════════════════════════
// Forward Dictation Sequencer (Direct Continuous String Matching)
//
// Per-word sequential matching with anchored consumption:
// 1. Slice the continuous ASR string at the character anchor.
// 2. Try matching the current word. If GREEN → commit, advance anchor & cursor.
// 3. If current word fails, try skip+1 and skip+2 (omission detection).
// 4. If nothing matches → stay NEUTRAL, wait for more text.
// 5. Loop: after each commit, immediately try the next word.
// ═══════════════════════════════════════════════════════════════════════════════

class DictationSequencer {
  final void Function(Map<String, dynamic> event) onEvent;

  // ── Reference ──
  List<int> wordBoundaries = [];
  String fullPhonemes = '';
  bool isTajweed = false;
  int currentSurahNumber = 0;
  List<List<WordTajweedRule>>? surahWordRules;

  /// Global word indices where each ayah starts (may be empty when the
  /// caller does not supply them). Drives reread-restart detection and
  /// whole-ayah verdict reset.
  List<int> ayahStartWords = [];

  // ── ASR Stream ──
  String currentSegmentAsrText = '';
  List<double> currentSegmentTimestamps = [];
  int asrCharAnchor = 0;
  int _trimmedOffset = 0;
  String? _pendingTail;
  int _lastReanchorAttemptOffset = -1;
  int _lastReanchorAttemptLen = -1;
  int _lastRereadPrecheckOffset = -1;
  int _lastRereadPrecheckLen = -1;

  // ── Tracking ──
  int targetWordCursor = 0;
  final Set<int> committedGreenWords = {};
  final Set<int> committedRedWords = {};
  String? lastMatchedPhoneme;

  // =========================================================================
  // [EARLY MATCHING / FAST WORD COMMITTING - TAJWEED OFF]
  // -------------------------------------------------------------------------
  // Governed dynamically by `config.enableEarlyMatching`.
  // - When FALSE: All early matching, tail reservation, and shield logic are
  //   completely skipped. Sequencer behaves 100% identically to baseline.
  // - When TRUE:  Shield holds upcoming words while trailing Madd/vowels decay.
  // =========================================================================
  final QuranDictationMatcher _matcher = QuranDictationMatcher();
  TrackerConfig config = const TrackerConfig();

  DictationSequencer(this.onEvent);

  /// Updates the tracking configuration dynamically at runtime.
  void updateConfig(TrackerConfig newConfig) {
    config = newConfig;
  }

  int get _wordCount => max(0, wordBoundaries.length - 1);

  void debugLog(String message) {
    final buf = (asrCharAnchor < currentSegmentAsrText.length)
        ? currentSegmentAsrText.substring(asrCharAnchor)
        : '';
    onEvent(DebugLogEvent(message: message, asrBuffer: buf).toMap());
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // Public API (called from Isolate message handler)
  // ─────────────────────────────────────────────────────────────────────────────

  void setSurahReference(SetSurahReferenceCommand cmd) {
    currentSurahNumber = cmd.surahNumber;
    fullPhonemes = cmd.fullPhonemes.replaceAll(' ', '');
    wordBoundaries = cmd.boundaries;
    isTajweed = cmd.isTajweed;
    surahWordRules = cmd.wordRules;
    ayahStartWords = cmd.ayahStartWords;

    committedGreenWords.clear();
    committedRedWords.clear();
    asrCharAnchor = 0;
    _trimmedOffset = 0;
    _pendingTail = null;
    _lastReanchorAttemptOffset = -1;
    _lastReanchorAttemptLen = -1;

    if (cmd.forceClear) {
      currentSegmentAsrText = '';
      currentSegmentTimestamps = [];
    }

    targetWordCursor = cmd.startGlobalWord.clamp(0, _wordCount);
    lastMatchedPhoneme = null;

    debugLog(
      '📖 Surah $currentSurahNumber | $_wordCount words | cursor=$targetWordCursor | tajweed=$isTajweed',
    );

    if (!cmd.forceClear && currentSegmentAsrText.isNotEmpty) {
      _processSequence();
    }
  }

  void jumpToWord(JumpToWordCommand cmd) {
    targetWordCursor = cmd.globalWordIndex.clamp(0, _wordCount);
    currentSegmentAsrText = '';
    currentSegmentTimestamps = [];
    asrCharAnchor = 0;
    _trimmedOffset = 0;
    _pendingTail = null;
    _lastReanchorAttemptOffset = -1;
    _lastReanchorAttemptLen = -1;
    lastMatchedPhoneme = null;
    committedGreenWords.removeWhere((w) => w >= targetWordCursor);
    committedRedWords.removeWhere((w) => w >= targetWordCursor);
    debugLog('🎯 Jumped to word $targetWordCursor');
  }

  void syncStream(SyncStreamCommand cmd) {
    if (cmd.isNewSegment || cmd.asrText.length < _trimmedOffset) {
      currentSegmentAsrText = '';
      currentSegmentTimestamps = [];
      asrCharAnchor = 0;
      _trimmedOffset = 0;
      _pendingTail = null;
      _lastReanchorAttemptOffset = -1;
      _lastReanchorAttemptLen = -1;
      debugLog('🔄 New segment');
    }
    // New tokens re-arm the watchdog's bounded forced advances.
    _watchdogForcedAdvances = 0;
    currentSegmentAsrText = cmd.asrText.substring(_trimmedOffset);
    final int tsStart = min(_trimmedOffset, cmd.timestamps.length);
    currentSegmentTimestamps = cmd.timestamps.sublist(tsStart);
    _processSequence();
  }

  /// At a detected speech pause, report unresolved recognized speech without
  /// committing a verdict or advancing the cursor. Silence alone is not a flag.
  void reviewPause() {
    if (targetWordCursor >= _wordCount ||
        asrCharAnchor >= currentSegmentAsrText.length) return;
    if (_pendingTail != null) return;
    final remaining = currentSegmentAsrText.substring(asrCharAnchor).trim();
    if (remaining.runes.length < 2) return;

    // A full, exact replay of the preceding reference word may be deliberate.
    // Do not consume it or claim a repetition: recognizer output is uncertain.
    // Only suppress this optional pause hint when the replay is unambiguous
    // relative to the current word. Normal alignment remains unchanged.
    if (targetWordCursor > 0) {
      final previous = fullPhonemes.substring(
          wordBoundaries[targetWordCursor - 1],
          wordBoundaries[targetWordCursor]);
      final current = fullPhonemes.substring(wordBoundaries[targetWordCursor],
          wordBoundaries[targetWordCursor + 1]);
      if (previous.runes.length >= 4 &&
          remaining == previous &&
          !previous.startsWith(current) &&
          !current.startsWith(previous)) {
        return;
      }
    }
    // A correct partial word at a pause resembles the expected word;
    // only flag when the speech clearly does not (wrong word attempt).
    // Suppress when the heard skeleton mostly matches the expected word
    // in order (lagging partial / garbled-but-correct), not only when it
    // covers most of the reference: a half-emitted correct word covers
    // little of the reference yet is almost entirely explained by it.
    final currentRef = _getWordReference(targetWordCursor);
    if (_skeletonSimilarity(currentRef, remaining) > 0.34 ||
        _skeletonCoverage(remaining, currentRef) >= 0.6) {
      return;
    }
    onEvent(WordMatchedEvent(
      wordId: targetWordCursor,
      surahNumber: currentSurahNumber,
      cleanAsr: remaining,
      isUncertain: true,
      isPauseHint: true,
      expectedPhonemes: currentRef,
    ).toMap());
  }

  /// Recitation stopped: no more speech is coming to confirm the pending
  /// frontier word, so finalize its verdict now (green / tentative / red)
  /// instead of leaving the last word unhighlighted.
  void flushPending() {
    if (targetWordCursor >= _wordCount) return;
    _pendingTail = null;
    _processSequence(forceFrontier: true);
    // Speech remains that matches nothing: it was an attempt at the
    // pending word. A whole different word is red; speech still
    // resembling the word (possible ASR garble) is tentative amber.
    if (targetWordCursor < _wordCount &&
        asrCharAnchor < currentSegmentAsrText.length &&
        currentSegmentAsrText.substring(asrCharAnchor).trim().length >= 3 &&
        !committedGreenWords.contains(targetWordCursor) &&
        !committedRedWords.contains(targetWordCursor)) {
      if (_isWholeWordSubstitution(_getWordReference(targetWordCursor),
          currentSegmentAsrText.substring(asrCharAnchor))) {
        _commitRed(targetWordCursor, targetWordCursor,
            heard: currentSegmentAsrText.substring(asrCharAnchor));
        targetWordCursor++;
        return;
      }
      _commitUncertain(
        targetWordCursor,
        WordMatchResult(
          pathCost: 1.0,
          tokensConsumed: 0,
          cleanAsr: currentSegmentAsrText.substring(asrCharAnchor),
          timestamps: const [],
          trace: const [],
        ),
      );
      targetWordCursor++;
    }
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // Core Tracking Loop
  // ─────────────────────────────────────────────────────────────────────────────

  // ─────────────────────────────────────────────────────────────────────────────
  // [EARLY MATCHING - TAIL DRAIN HELPER: START]
  // Absorbs prolonged Madd vowels or unuttered trailing letters of an early-committed
  // word. If reciter moves on to next word (non-tail phoneme), lifts immediately.
  // ─────────────────────────────────────────────────────────────────────────────
  void _drainPendingTail() {
    if (!config.enableEarlyMatching) {
      _pendingTail = null;
      return;
    }
    if (_pendingTail == null || _pendingTail!.isEmpty) return;
    int tailIdx = 0;
    while (asrCharAnchor < currentSegmentAsrText.length &&
        tailIdx < _pendingTail!.length) {
      final int code = currentSegmentAsrText.codeUnitAt(asrCharAnchor);
      final int expectedCode = _pendingTail!.codeUnitAt(tailIdx);
      if (code == expectedCode) {
        asrCharAnchor++;
        tailIdx++;
      } else if (PhoneticCostEngine.isMaddVowel(expectedCode) &&
          PhoneticCostEngine.isMaddVowel(code)) {
        // Absorbs repeated / prolonged vowel frames without advancing tailIdx
        asrCharAnchor++;
      } else {
        // Non-tail sound arrived (reciter moved on to next word); lift shield immediately
        _pendingTail = null;
        return;
      }
    }
    if (tailIdx >= _pendingTail!.length) {
      _pendingTail = null;
    }
  }
  // [EARLY MATCHING - TAIL DRAIN HELPER: END]
  // ─────────────────────────────────────────────────────────────────────────────

  void _processSequence({bool forceFrontier = false}) {
    final int wordCount = _wordCount;

    while (asrCharAnchor < currentSegmentAsrText.length &&
        targetWordCursor < wordCount) {
      // [EARLY MATCHING - FRONTIER SHIELD: START]
      // When early matching is enabled and Tajweed is OFF, drain unuttered tail
      // phonemes from previous word before matching the next word.
      if (config.enableEarlyMatching && !isTajweed && _pendingTail != null) {
        _drainPendingTail();
        if (_pendingTail != null) break;
      }
      // [EARLY MATCHING - FRONTIER SHIELD: END]

      final unconsumed = currentSegmentAsrText.substring(asrCharAnchor);
      final int tsStart = min(asrCharAnchor, currentSegmentTimestamps.length);
      final unconsumedTs = currentSegmentTimestamps.sublist(tsStart);

      bool matched = false;
      bool waitingForPartial = false;
      bool waitingForConfirmation = false;

      // Ayah-restart pre-check: repeating an ayah to correct it can
      // spuriously "match" the forward word by subsequence alignment
      // (cost ~0.25), which would steal the reread and cascade false
      // verdicts. If the forward word matches poorly but the speech
      // strongly matches an earlier ayah start + its next word, the
      // reread wins. A good forward match (e.g. a refrain's second
      // occurrence) always wins over rewinding.
      if (targetWordCursor > 0 &&
          unconsumed.length >= 8 &&
          ayahStartWords.isNotEmpty &&
          !(_lastRereadPrecheckOffset == asrCharAnchor &&
              _lastRereadPrecheckLen == currentSegmentAsrText.length)) {
        _lastRereadPrecheckOffset = asrCharAnchor;
        _lastRereadPrecheckLen = currentSegmentAsrText.length;
        final forward = _matcher.matchWord(
          asrText: unconsumed,
          asrTimestamps: unconsumedTs,
          fullPhonemes: fullPhonemes,
          refStart: wordBoundaries[targetWordCursor],
          refEnd: wordBoundaries[targetWordCursor + 1],
          config: config,
          isTajweed: isTajweed,
          freeStartLimit: 2,
        );
        final double forwardCost =
            (forward == null || forward.isPartial) ? 1.0 : forward.pathCost;
        if (forwardCost > 0.15 &&
            _attemptRereadRewind(unconsumed, unconsumedTs,
                ayahStartOnly: true, maxScore: 0.30)) {
          continue;
        }
      }

      // Outer loop: how many words to SKIP (0 = no skip, 1 = skip W, etc.).
      // Skips beyond the configured lookahead (a dropped ayah segment)
      // are allowed only with a strong match confirmed by the following
      // word, so a whole skipped segment flags red instead of stalling
      // into a silent re-anchor, while mutashabihat (repeated/similar
      // verses) cannot pull the cursor ahead on a refrain alone.
      final int effectiveMaxSkip = max(config.maxSkipWords, 6);
      for (int skip = 0;
          skip <= effectiveMaxSkip && targetWordCursor + skip < wordCount;
          skip++) {
        final int startW = targetWordCursor + skip;

        // Inner loop: try single word first, then try merging with the next word (Wasl handling)
        for (int merge = 1; merge <= 2; merge++) {
          final int endW = startW + merge - 1;
          if (endW >= wordCount) break;

          final int refStart = wordBoundaries[startW];
          final int refEnd = (endW + 1 < wordBoundaries.length)
              ? wordBoundaries[endW + 1]
              : fullPhonemes.length;

          final result = _matcher.matchWord(
            asrText: unconsumed,
            asrTimestamps: unconsumedTs,
            fullPhonemes: fullPhonemes,
            refStart: refStart,
            refEnd: refEnd,
            config: config,
            isTajweed: isTajweed,
            // Current word: only jitter may be skipped free, so a wrong
            // pronunciation cannot be swallowed. Lookahead: the skipped
            // word's attempt must be consumable to flag it red.
            freeStartLimit: skip == 0 ? 2 : 16,
            allowFrontierCommit: forceFrontier,
          );

          if (result != null) {
            if (result.isPartial) {
              if (skip == 0) {
                waitingForPartial = true;
                break; // Stop looking ahead, wait for next segment
              } else {
                continue; // A future word is partially matched, ignore for now
              }
            }

            if (result.tokensConsumed > 0) {
              // Ensure that merged words are actually legitimate boundary-merges (Wasl/Idgham)
              if (merge > 1 &&
                  !_isValidMerge(result, startW, endW, unconsumed)) {
                continue; // Reject this merge and try another combination
              }

              // Mutashabihat / long-skip guard: a jump over several
              // words, or onto a word whose text repeats nearby (a
              // refrain), needs a strong match plus following-word
              // confirmation before the cursor may commit past the
              // boundary. Without confirmation yet, wait for more
              // speech instead of jumping on ambiguous wording.
              if (!forceFrontier &&
                  skip > 0 &&
                  _skipNeedsConfirmation(skip, startW) &&
                  !_skipConfirmed(result, endW, unconsumed, unconsumedTs)) {
                waitingForConfirmation = true;
                break;
              }

              // 1. Skipped words: red needs per-word evidence. The only
              // speech attributable to a skipped word is the leading
              // speech before the matched word, and it can only stand
              // for the FIRST skipped word: if that speech is a whole
              // different word (strict substitution) that word is red
              // with the actually-heard speech as evidence. Every other
              // skipped word has no heard evidence — absent speech may
              // be an omission or an ASR drop/lag — so it is yellow
              // unsure, never red, and its heard text stays empty
              // instead of fabricating the next expected word.
              final String leadingSpeech = result.leadingSkipped > 0
                  ? unconsumed.substring(
                      0, min(result.leadingSkipped, unconsumed.length))
                  : '';
              final bool wholeWordWrong = result.leadingSkipped >= 3 &&
                  _isWholeWordSubstitution(
                      _getWordReference(targetWordCursor), leadingSpeech);
              for (int s = 0; s < skip; s++) {
                final int skippedWord = targetWordCursor + s;
                if (s == 0 && wholeWordWrong) {
                  _commitRed(skippedWord, skippedWord, heard: leadingSpeech);
                } else {
                  _commitUncertain(skippedWord, result,
                      heard: s == 0 && result.leadingSkipped >= 3
                          ? leadingSpeech
                          : '');
                }
              }
              // 2. Commit the matched (or merged) words with a verdict:
              // a word that only matched with real consonant errors, or
              // after a whole extra inserted word, flags RED instead of
              // passing green inside the acceptance threshold.
              for (int m = 0; m < merge; m++) {
                final w = startW + m;
                _commitVerdict(w, result, unconsumed, unconsumedTs,
                    insertedSpeech:
                        skip == 0 && m == 0 ? result.leadingSkipped : 0,
                    capRedAtFrontier: forceFrontier);
              }

              asrCharAnchor += result.tokensConsumed;
              targetWordCursor = endW + 1;
              matched = true;
              _lastReanchorAttemptOffset = -1;
              _lastReanchorAttemptLen = -1;

              // ─────────────────────────────────────────────────────────────────
              // [EARLY MATCHING - TAIL RESERVATION: START]
              // -----------------------------------------------------------------
              // If early matching is active and Tajweed is OFF:
              // When a word commits early (before reciter finished trailing letters),
              // reserve the remaining unuttered phonemes as `_pendingTail`.
              // Upcoming words won't be allowed to match against these leftovers.
              // If `enableEarlyMatching == false`, this block is completely skipped.
              // -----------------------------------------------------------------
              if (config.enableEarlyMatching && !isTajweed) {
                final int wordRefEnd = (endW + 1 < wordBoundaries.length)
                    ? wordBoundaries[endW + 1]
                    : fullPhonemes.length;
                int lastMatchedRef = -1;
                for (int k = result.trace.length - 1; k >= 0; k--) {
                  if (result.trace[k].opType != 'delete') {
                    lastMatchedRef = result.trace[k].refIdx;
                    break;
                  }
                }
                if (lastMatchedRef != -1 && lastMatchedRef < wordRefEnd - 1) {
                  _pendingTail = fullPhonemes.substring(
                    lastMatchedRef + 1,
                    wordRefEnd,
                  );
                  _drainPendingTail();
                } else {
                  _pendingTail = null;
                }
              }
              // [EARLY MATCHING - TAIL RESERVATION: END]
              // ─────────────────────────────────────────────────────────────────
              break;
            }
          }
        }

        if (matched || waitingForPartial || waitingForConfirmation) break;
      }

      if (!matched) {
        // Reread recovery (both modes): the reciter went back and repeated
        // earlier words (typically restarting the ayah). The forward-only
        // cursor could never follow that, so tracking desynced for good.
        if (!waitingForPartial &&
            _attemptRereadRewind(unconsumed, unconsumedTs)) {
          continue;
        }
        // [AUTO RE-ANCHOR - LOSS OF TRACKING RECOVERY: START]
        // Recover synchrony when the reciter skips ahead (both modes; the
        // ambiguity guard inside suppresses refrain jumps). If unconsumed
        // speech exceeds the stall threshold, any local partial match on
        // the current word was merely an accidental prefix collision.
        if (config.enableAutoReanchor) {
          final int oldCursor = targetWordCursor;
          _attemptAutoReanchor();
          if (targetWordCursor != oldCursor) {
            // Re-anchored: continue loop to immediately test & commit the new word
            continue;
          }
        }
        // [AUTO RE-ANCHOR - LOSS OF TRACKING RECOVERY: END]
        // Cursor watchdog: tokens keep advancing but the cursor word
        // has not moved. Guarantee advancement instead of staying
        // stuck on one word while recitation continues past it.
        if (!waitingForPartial &&
            _watchdogAdvance(unconsumed, unconsumedTs)) {
          continue;
        }
        break; // Wait for more ASR text
      }
    }

    // Sliding-window head-trimming:
    // Keep a generous 50-phoneme cushion (~7-9 words) of consumed text.
    // If consumed text exceeds 100 phonemes, trim the oldest text from the head.
    const int keepCushion = 50;
    if (asrCharAnchor > keepCushion + 50) {
      final int trim = asrCharAnchor - keepCushion;
      _trimmedOffset += trim;
      currentSegmentAsrText = currentSegmentAsrText.substring(trim);
      currentSegmentTimestamps = currentSegmentTimestamps.sublist(
        min(trim, currentSegmentTimestamps.length),
      );
      asrCharAnchor = keepCushion;
    }
  }

  bool _isAyahStart(int w) => ayahStartWords.contains(w);

  /// First word index after the ayah containing [w] (or the surah end
  /// when ayah boundaries were not supplied).
  int _ayahEndExclusive(int w) {
    for (final start in ayahStartWords) {
      if (start > w) return start;
    }
    return _wordCount;
  }

  /// Resets every verdict from [target] through [throughInclusive] via
  /// neutral events (descending, so the UI's active ayah settles on the
  /// rewound word). The UI store follows neutrals, so a repeated ayah
  /// starts with a clean slate and its mistakes are never double
  /// counted: old red/yellow/amber verdicts are gone before the new
  /// pass writes its own. Uncommitted words in range (pause hints) are
  /// reset too.
  void _resetVerdictsFrom(int target, int throughInclusive) {
    final int through = min(throughInclusive, _wordCount - 1);
    // Only words with a committed verdict need a neutral reset event.
    // Emitting one per word in range floods the UI thread on long
    // surahs (thousands of synchronous notifications) and froze
    // tracking in v32 when ayah boundaries were missing.
    final committed = <int>{
      ...committedGreenWords.where((w) => w >= target && w <= through),
      ...committedRedWords.where((w) => w >= target && w <= through),
    }.toList()
      ..sort((a, b) => b.compareTo(a));
    for (final w in committed) {
      onEvent(WordMatchedEvent(
        wordId: w,
        surahNumber: currentSurahNumber,
        cleanAsr: '',
        isNeutral: true,
      ).toMap());
    }
    committedGreenWords.removeWhere((w) => w >= target);
    committedRedWords.removeWhere((w) => w >= target);
  }


  // ─────────────────────────────────────────────────────────────────────────────
  // CURSOR WATCHDOG
  // The cursor must never stay stuck: if recognized tokens keep
  // advancing while the cursor word does not move (garbled word, ASR
  // drop, divergence the re-anchor could not resolve), force progress.
  // First choice is evidence-based: scan ahead for the furthest word
  // that strongly matches the accumulated speech (confirmed by its
  // following word) and jump there, flagging jumped-over words yellow
  // unsure. If nothing matches at all after a long stall, advance one
  // word as yellow unsure and consume a word-sized slice of speech so
  // following words get their chance. The cursor always stays a valid
  // word index; it never disappears.
  // ─────────────────────────────────────────────────────────────────────────────
  int _watchdogForcedAdvances = 0;

  bool _watchdogAdvance(String unconsumed, List<double> unconsumedTs) {
    final int scanThreshold = max(24, config.reanchorStallThreshold);
    if (unconsumed.length < scanThreshold) return false;
    if (targetWordCursor >= _wordCount) return false;

    // 1. Furthest strongly-matched word ahead in the buffer. The
    // normal skip loop only looks 6 words ahead with a capped free
    // start; a long garbled/dropped stretch needs a wider scan.
    final int scanTo = min(_wordCount - 1, targetWordCursor + 16);
    int? bestWord;
    WordMatchResult? bestResult;
    double bestScore = double.infinity;
    for (int w = targetWordCursor + 1; w <= scanTo; w++) {
      final result = _matcher.matchWord(
        asrText: unconsumed,
        asrTimestamps: unconsumedTs,
        fullPhonemes: fullPhonemes,
        refStart: wordBoundaries[w],
        refEnd: wordBoundaries[w + 1],
        config: config,
        isTajweed: isTajweed,
        freeStartLimit: unconsumed.length,
      );
      if (result == null || result.isPartial || result.tokensConsumed <= 0) {
        continue;
      }
      if (result.pathCost > 0.22) continue;
      // Confirmation by the following word, unless so much speech has
      // accumulated that waiting longer cannot disambiguate further.
      final bool confirmed = _skipConfirmed(result, w, unconsumed, unconsumedTs) ||
          (unconsumed.length >= scanThreshold * 2 && result.pathCost <= 0.18);
      if (!confirmed) continue;
      // Prefer the nearest strong match; only a clearly better match
      // further ahead wins, so a later refrain cannot steal the jump.
      final double score = result.pathCost + (w - targetWordCursor) * 0.01;
      if (score < bestScore) {
        bestScore = score;
        bestWord = w;
        bestResult = result;
      }
    }

    if (bestWord != null && bestResult != null) {
      final int w = bestWord;
      final WordMatchResult result = bestResult;
      debugLog(
        '🐕 [WATCHDOG] Cursor stuck at $targetWordCursor with '
        '${unconsumed.length} unconsumed tokens; jumping to matched '
        'word $w (cost ${result.pathCost.toStringAsFixed(2)})',
      );
      final String leadingSpeech = result.leadingSkipped > 0
          ? unconsumed.substring(
              0, min(result.leadingSkipped, unconsumed.length))
          : '';
      final bool wholeWordWrong = result.leadingSkipped >= 3 &&
          _isWholeWordSubstitution(
              _getWordReference(targetWordCursor), leadingSpeech);
      for (int skipped = targetWordCursor; skipped < w; skipped++) {
        if (skipped == targetWordCursor && wholeWordWrong) {
          _commitRed(skipped, skipped, heard: leadingSpeech);
        } else {
          _commitUncertain(skipped, result, heard: '');
        }
      }
      _commitVerdict(w, result, unconsumed, unconsumedTs);
      asrCharAnchor += result.tokensConsumed;
      targetWordCursor = w + 1;
      _watchdogForcedAdvances = 0;
      _pendingTail = null;
      return true;
    }

    // 2. Nothing ahead matches after a long stall: force one word of
    // progress as yellow unsure. Bounded per stall so a huge garbled
    // buffer cannot cascade through the whole surah in one call; new
    // tokens re-arm it.
    final int hardThreshold = max(64, scanThreshold * 2);
    if (unconsumed.length < hardThreshold) return false;
    if (_watchdogForcedAdvances >= 4) return false;
    final int w = targetWordCursor;
    final int refLen = wordBoundaries[w + 1] - wordBoundaries[w];
    final int consume = min(unconsumed.length, max(4, refLen));
    debugLog(
      '🐕 [WATCHDOG] No match ahead of word $w after '
      '${unconsumed.length} tokens; forcing advance (yellow unsure)',
    );
    _commitUncertain(
      w,
      const WordMatchResult(
        pathCost: 1.0,
        tokensConsumed: 0,
        cleanAsr: '',
        timestamps: [],
        trace: [],
      ),
      heard: unconsumed.substring(0, consume),
    );
    asrCharAnchor += consume;
    targetWordCursor = w + 1;
    _watchdogForcedAdvances++;
    _pendingTail = null;
    return true;
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // REREAD REWIND
  // The reciter repeats earlier words (restarting the ayah, or correcting a
  // word). Detection is deliberately strict to avoid false rewinds on common
  // words: a candidate earlier word must match well AND be confirmed by the
  // following word matching the remaining speech (or be a long exact match
  // with nothing after it yet). On rewind, old verdicts from that word on
  // are cleared via neutral events so highlights reset and the repeated
  // recitation is tracked fresh.
  // ─────────────────────────────────────────────────────────────────────────────
  bool _attemptRereadRewind(String unconsumed, List<double> unconsumedTs,
      {bool ayahStartOnly = false, double? maxScore}) {
    if (targetWordCursor == 0 || unconsumed.length < 4) return false;
    const int lookbackWords = 48;
    const double maxCost = 0.20;
    // Restarting an ayah to correct it is the common reread: the first
    // word may be garbled or pronounced differently from the first
    // attempt, so an ayah-start candidate gets a slightly wider cost
    // allowance, still requiring following-word confirmation.
    const double ayahStartMaxCost = 0.28;
    final int from = max(0, targetWordCursor - lookbackWords);

    int? bestWord;
    double bestScore = double.infinity;

    for (int w = from; w < targetWordCursor; w++) {
      if (ayahStartOnly && !_isAyahStart(w)) continue;
      final result = _matcher.matchWord(
        asrText: unconsumed,
        asrTimestamps: unconsumedTs,
        fullPhonemes: fullPhonemes,
        refStart: wordBoundaries[w],
        refEnd: wordBoundaries[w + 1],
        config: config,
        isTajweed: isTajweed,
      );
      if (result == null || result.isPartial || result.tokensConsumed <= 0) {
        continue;
      }
      final bool ayahStart = _isAyahStart(w);
      if (result.pathCost > (ayahStart ? ayahStartMaxCost : maxCost)) {
        continue;
      }

      final int consumed = result.tokensConsumed;
      final String rest =
          unconsumed.substring(min(consumed, unconsumed.length));
      final int refLen = wordBoundaries[w + 1] - wordBoundaries[w];

      double score;
      if (rest.isEmpty) {
        // Single repeated word, nothing after it yet: only trust a long,
        // near-exact match (short common words are too ambiguous).
        if (refLen < 6 || result.pathCost > 0.12) continue;
        score = result.pathCost;
      } else {
        if (w + 1 >= _wordCount) continue;
        final tsRest = unconsumedTs.length > consumed
            ? unconsumedTs.sublist(consumed)
            : const <double>[];
        final confirm = _matcher.matchWord(
          asrText: rest,
          asrTimestamps: tsRest,
          fullPhonemes: fullPhonemes,
          refStart: wordBoundaries[w + 1],
          refEnd: wordBoundaries[w + 2],
          config: config,
          isTajweed: isTajweed,
        );
        if (confirm == null) continue;
        if (confirm.isPartial) {
          // Next word is mid-utterance and prefix-matching: weak confirm,
          // only with a strong first word.
          if (result.pathCost > 0.10) continue;
          score = result.pathCost + 0.05;
        } else {
          if (confirm.pathCost > (ayahStart ? 0.25 : maxCost)) continue;
          score = result.pathCost + confirm.pathCost;
        }
        // Prefer an ayah restart over an equally good mid-ayah match:
        // repeating the ayah to correct it starts at its first word.
        if (ayahStart) score -= 0.02;
      }

      // Prefer the best-scoring candidate; on ties prefer the nearest
      // preceding start (the ayah just read, not a distant refrain).
      if (score < bestScore - 0.001 ||
          ((score - bestScore).abs() <= 0.001 &&
              bestWord != null &&
              w > bestWord)) {
        bestScore = score;
        bestWord = w;
      }
    }

    if (bestWord == null) return false;
    if (maxScore != null && bestScore > maxScore) return false;
    // Mutashabihat: a far rewind (e.g. to an earlier refrain) needs
    // longer confirmed context than a near ayah restart.
    if (targetWordCursor - bestWord > 16 && unconsumed.length < 14) {
      return false;
    }
    final int target = bestWord;
    debugLog(
      '⏪ [REREAD] Rewinding cursor $targetWordCursor -> $target '
      '(score ${bestScore.toStringAsFixed(2)}'
      '${_isAyahStart(target) ? ', ayah restart' : ''})',
    );
    // Reset every verdict the repeated pass will re-track: from the
    // rewind point through the furthest word already read, and at
    // least through the end of the ayah being repeated. No stale
    // verdict survives ahead of the cursor, so the store (and any
    // mistake counter reading it) counts only the new pass.
    final int resetThrough = ayahStartWords.isEmpty
        ? targetWordCursor
        : max(targetWordCursor, _ayahEndExclusive(target) - 1);
    _resetVerdictsFrom(target, resetThrough);
    targetWordCursor = target;
    _pendingTail = null;
    lastMatchedPhoneme = null;
    _lastReanchorAttemptOffset = -1;
    _lastReanchorAttemptLen = -1;
    return true;
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // [AUTO RE-ANCHORING - RECOVERY HELPER: START]
  // ─────────────────────────────────────────────────────────────────────────────

  int _findWordIndexAtPhonemeOffset(int charOffset) {
    if (wordBoundaries.isEmpty) return 0;
    int low = 0;
    int high = wordBoundaries.length - 1;
    int found = 0;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (wordBoundaries[mid] <= charOffset) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return found.clamp(0, _wordCount);
  }

  ({int wordIndex, int dist, int probeOffset})? _probeQueryWindow(
    String queryText,
    int offset,
  ) {
    final int qLen = queryText.length;
    if (qLen < min(18, config.reanchorStallThreshold)) return null;

    final int maxDist = (qLen * 0.22).toInt();
    final List<FuzzyMatch> matches =
        findNearMatches(queryText, fullPhonemes, maxDist);
    if (matches.isEmpty) return null;

    final List<({int wordIndex, int dist})> candidateWords = [];
    for (final m in matches) {
      final int w = _findWordIndexAtPhonemeOffset(m.start);
      if (w != targetWordCursor && w != targetWordCursor + 1) {
        candidateWords.add((wordIndex: w, dist: m.dist));
      }
    }
    if (candidateWords.isEmpty) return null;

    // Mutashabihat protection, nearest plausible position first: a
    // candidate near the cursor whose distance is only slightly worse
    // than a far candidate (typically a later refrain occurrence) wins.
    // The tracker must not jump ahead to a similar ayah while the
    // reciter is plausibly still at the earlier one.
    candidateWords.sort((a, b) {
      final int da = (a.wordIndex - targetWordCursor).abs();
      final int db = (b.wordIndex - targetWordCursor).abs();
      final bool aNear = da <= 8;
      final bool bNear = db <= 8;
      if (aNear != bNear) {
        final near = aNear ? a : b;
        final far = aNear ? b : a;
        if (near.dist <= far.dist + 3) return aNear ? -1 : 1;
      }
      if (a.dist != b.dist) return a.dist.compareTo(b.dist);
      final bool aForward = a.wordIndex > targetWordCursor;
      final bool bForward = b.wordIndex > targetWordCursor;
      if (aForward != bForward) return aForward ? -1 : 1;
      return da.compareTo(db);
    });
    final best = candidateWords[0];

    // Anti-Ambiguity / Mutashabihat Guard:
    // If there is another candidate at a distant verse (> 2 words apart) with a close
    // edit distance, it is an ambiguous refrain/verse. Suppress the jump
    // until longer following context disambiguates it. Far jumps need a
    // wider margin and a longer query than near recoveries.
    final bool farJump = (best.wordIndex - targetWordCursor).abs() > 10;
    if (farJump && qLen < 30) {
      debugLog(
        '⚠️ [RE-ANCHOR MUTASHABIHAT] Suppressed far jump to word ${best.wordIndex} on short query ($qLen)',
      );
      return null;
    }
    final int margin = farJump ? 5 : 3;
    for (int i = 1; i < candidateWords.length; i++) {
      final c = candidateWords[i];
      if ((c.wordIndex - best.wordIndex).abs() > 2 &&
          (c.dist - best.dist) < margin) {
        debugLog(
          '⚠️ [RE-ANCHOR AMBIGUITY] Suppressed jump between word ${best.wordIndex} (dist ${best.dist}) and ${c.wordIndex} (dist ${c.dist})',
        );
        return null;
      }
    }

    return (wordIndex: best.wordIndex, dist: best.dist, probeOffset: offset);
  }

  void _attemptAutoReanchor() {
    if (!config.enableAutoReanchor) return;
    if (wordBoundaries.isEmpty || fullPhonemes.isEmpty) return;

    final int unconsumedLen = currentSegmentAsrText.length - asrCharAnchor;
    if (unconsumedLen < config.reanchorStallThreshold) return;

    final int currentTotalLen = currentSegmentAsrText.length;
    if (_lastReanchorAttemptOffset == asrCharAnchor &&
        _lastReanchorAttemptLen == currentTotalLen) {
      return;
    }
    _lastReanchorAttemptOffset = asrCharAnchor;
    _lastReanchorAttemptLen = currentTotalLen;

    final String rawQuery = currentSegmentAsrText.substring(asrCharAnchor);

    // 1. Try full unconsumed query (up to 64 chars, Myers bit-parallel single-word limit)
    // When reciter continues past an ambiguous refrain, the combined multi-verse query
    // resolves the ambiguity uniquely with 100% precision!
    final int fullLen = min(64, rawQuery.length);
    var result = _probeQueryWindow(rawQuery.substring(0, fullLen), 0);

    // 2. If full query is ambiguous or no match, try standard front window (first 36 chars)
    if (result == null && fullLen > 36) {
      result = _probeQueryWindow(rawQuery.substring(0, 36), 0);
    }

    // 3. If front is ambiguous or no match, and buffer has accumulated more speech,
    // probe the latest tail window (~28 chars) where the reciter is currently speaking!
    if (result == null && rawQuery.length > 28) {
      final int tailLen = min(28, rawQuery.length);
      final int tailOffset = rawQuery.length - tailLen;
      result = _probeQueryWindow(rawQuery.substring(tailOffset), tailOffset);
    }

    if (result == null) return;

    // A far backward jump is far more likely a refrain/similar-verse
    // confusion than a genuine reread (near rereads are handled by the
    // reread rewind with strict confirmation). Refuse it.
    if (result.wordIndex < targetWordCursor - 12) {
      debugLog(
        '⚠️ [RE-ANCHOR MUTASHABIHAT] Suppressed far backward jump $targetWordCursor -> ${result.wordIndex}',
      );
      return;
    }

    debugLog(
      '⚓ [AUTO RE-ANCHOR] Stalled at word $targetWordCursor -> Re-anchoring to word ${result.wordIndex} (dist: ${result.dist}, offset: ${result.probeOffset})',
    );

    asrCharAnchor += result.probeOffset;
    final int oldCursor = targetWordCursor;
    targetWordCursor = result.wordIndex;
    _pendingTail = null;
    lastMatchedPhoneme = null;
    if (targetWordCursor > oldCursor) {
      // Words jumped over have no per-word heard evidence: they may
      // have been skipped, misrecited, or simply dropped/lagged by
      // the recognizer while tracking was lost. Flag them yellow
      // unsure instead of red; never fabricate heard speech for them.
      for (int w = oldCursor; w < targetWordCursor; w++) {
        _commitUncertain(
          w,
          const WordMatchResult(
            pathCost: 1.0,
            tokensConsumed: 0,
            cleanAsr: '',
            timestamps: [],
            trace: [],
          ),
          heard: '',
        );
      }
    } else if (targetWordCursor < oldCursor) {
      // Backward recovery: reset verdicts from the new position
      // through the furthest word already read (see reread rewind).
      _resetVerdictsFrom(targetWordCursor, oldCursor);
    }
  }
  // ─────────────────────────────────────────────────────────────────────────────
  // [AUTO RE-ANCHORING - RECOVERY HELPER: END]
  // ─────────────────────────────────────────────────────────────────────────────

  // ─────────────────────────────────────────────────────────────────────────────
  // Commit Helpers
  // ─────────────────────────────────────────────────────────────────────────────

  /// Whether a skip jump needs following-word confirmation: long jumps
  /// (dropped ayah segment) and jumps onto a word whose exact text
  /// repeats nearby (mutashabihat refrain) are ambiguous on one word.
  bool _skipNeedsConfirmation(int skip, int startW) {
    if (skip > config.maxSkipWords) return true;
    final text = _getWordReference(startW);
    if (text.length < 4) return false;
    final from = max(0, targetWordCursor - 4);
    final to = min(_wordCount, startW + 25);
    for (int w = from; w < to; w++) {
      if (w != startW && _getWordReference(w) == text) return true;
    }
    return false;
  }

  /// Strong match + the following word also matches the remaining
  /// speech (or a long near-exact match with nothing after it yet).
  bool _skipConfirmed(WordMatchResult result, int endW, String unconsumed,
      List<double> unconsumedTs) {
    if (result.pathCost > 0.22) return false;
    final consumed = min(result.tokensConsumed, unconsumed.length);
    final rest = unconsumed.substring(consumed);
    final refLen = wordBoundaries[endW + 1] - wordBoundaries[endW];
    if (rest.isEmpty) {
      return refLen >= 7 && result.pathCost <= 0.08;
    }
    // Speech remains but there is no following word to confirm with:
    // a scattered-letter false match at the surah end must not commit.
    if (endW + 1 >= _wordCount) return false;
    final tsRest = unconsumedTs.length > consumed
        ? unconsumedTs.sublist(consumed)
        : const <double>[];
    final confirm = _matcher.matchWord(
      asrText: rest,
      asrTimestamps: tsRest,
      fullPhonemes: fullPhonemes,
      refStart: wordBoundaries[endW + 1],
      refEnd: wordBoundaries[endW + 2],
      config: config,
      isTajweed: isTajweed,
    );
    if (confirm == null) return false;
    if (confirm.isPartial) return result.pathCost <= 0.08;
    return confirm.pathCost <= 0.25 && confirm.leadingSkipped <= 2;
  }

  /// Per-word verdict tier: 0 green, 1 tentative (uncertain), 2 red.
  ///
  /// A single hard consonant discrepancy is indistinguishable from one
  /// ASR mishearing, which happens on correct reading throughout the
  /// Quran; the previous rule (one hard error in any word of <=8
  /// phonemes = red) therefore false-flagged correct recitation. Red now
  /// requires corroboration: two hard errors, one hard error dominating
  /// a short word, or a high overall cost. A lone hard error surfaces as
  /// a tentative amber flag instead of a definitive red, and extra
  /// inserted speech before the word is tentative too (its attribution
  /// to this word is uncertain).
  ({int tier, List<int> errorLetters, int letterCount, bool isHaraka}) _verdictTier(
      int w, WordMatchResult result, String slicedAsr, int insertedSpeech) {
    final refStart = wordBoundaries[w];
    final refEnd = wordBoundaries[w + 1];
    final refLen = max(1, refEnd - refStart);
    int hardErrors = 0;
    int vowelErrors = 0;
    final Set<int> vowelErrorLetters = {};
    double wordCost = 0.0;
    // Consonant positions in reading order, for letter-level highlight.
    final Map<int, int> consonantPos = {};
    for (int i = refStart; i < refEnd; i++) {
      final code = fullPhonemes.codeUnitAt(i);
      if (!PhoneticCostEngine.isTashkeel(code)) {
        consonantPos[i] = consonantPos.length;
      }
    }
    final int letterCount = max(1, consonantPos.length);
    final Set<int> errorLetters = {};
    for (final align in result.trace) {
      if (align.refIdx < refStart || align.refIdx >= refEnd) continue;
      final refCode = fullPhonemes.codeUnitAt(align.refIdx);
      if (align.opType == 'replace' &&
          align.predIdx >= 0 &&
          align.predIdx < slicedAsr.length) {
        final asrCode = slicedAsr.codeUnitAt(align.predIdx);
        final cost = PhoneticCostEngine.getSubstitutionCost(
            asrCode, refCode, config.acousticConfusionCost);
        wordCost += cost;
        if (cost >= 1.0 &&
            !PhoneticCostEngine.isTashkeel(asrCode) &&
            !PhoneticCostEngine.isTashkeel(refCode)) {
          hardErrors++;
          final pos = consonantPos[align.refIdx];
          if (pos != null) errorLetters.add(pos);
        }
        // Harakat check (v29): the model emits short vowels (fatha/
        // damma/kasra) as phonemes, so a wrong harakat is observable.
        // One swapped vowel is within ASR noise; two or more in one
        // word is a real harakat mistake. The letter carrying the
        // vowel (preceding consonant) is flagged.
        if (PhoneticCostEngine.isTashkeel(asrCode) &&
            PhoneticCostEngine.isTashkeel(refCode) &&
            asrCode != refCode) {
          vowelErrors++;
          for (int j = align.refIdx - 1; j >= refStart; j--) {
            final pos = consonantPos[j];
            if (pos != null) {
              vowelErrorLetters.add(pos);
              break;
            }
          }
        }
      } else if (align.opType == 'delete') {
        final cost = PhoneticCostEngine.getDeletionCost(
            fullPhonemes,
            align.refIdx,
            config.standardDeletionCost,
            config.acousticConfusionCost);
        wordCost += cost;
        // Madd/weak deletions are not hard errors: CTC routinely
        // under-emits long vowels (ا و ي ۥ ۦ) and hamza variants on a
        // correct reading, so a missing madd must not count toward a
        // red verdict or paint its letter as a mistake.
        if (cost >= 1.0 &&
            !PhoneticCostEngine.isTashkeel(refCode) &&
            !PhoneticCostEngine.isMaddVowel(refCode) &&
            !PhoneticCostEngine.isWeakLetter(refCode)) {
          hardErrors++;
          final pos = consonantPos[align.refIdx];
          if (pos != null) errorLetters.add(pos);
        }
      }
    }
    final norm = wordCost / refLen;
    final letters = errorLetters.toList()..sort();
    // RED only when the word is definitely wrong: at least two hard
    // consonant errors, those errors dominating the word's letters
    // (>= half), and a high overall cost. Two mishearings inside a
    // long word, or errors that do not dominate, are YELLOW = unsure
    // with the error letters red on amber. A single hard error is
    // likewise a letter mistake, never whole-word red: one ASR
    // mishearing must not accuse the reader.
    if (hardErrors >= 2 &&
        hardErrors / letterCount >= 0.5 &&
        norm >= 0.40) {
      // Keep the error letters: a frontier-capped red renders as amber
      // with those letters red instead of an unexplained yellow.
      return (tier: 2, errorLetters: letters, letterCount: letterCount, isHaraka: false);
    }
    // Amber requires an actual hard consonant error. Vowel/harakat cost
    // alone (norm) or extra inserted speech before a correctly-read word
    // must not paint a correct word yellow.
    if (hardErrors >= 1) {
      return (tier: 1, errorLetters: letters, letterCount: letterCount, isHaraka: false);
    }
    // Wrong harakat on 2+ letters: amber word, those letters red.
    // (Single-vowel swaps stay green: ASR vowel quality is noisy.)
    if (vowelErrors >= 2) {
      final vl = vowelErrorLetters.toList()..sort();
      return (tier: 1, errorLetters: vl, letterCount: letterCount, isHaraka: true);
    }
    return (tier: 0, errorLetters: const [], letterCount: letterCount, isHaraka: false);
  }

  /// Consonant skeleton: drop short vowels, collapse doubled letters
  /// (shaddah/madd single-emission in CTC output).
  static List<int> _skeleton(String s) {
    final out = <int>[];
    for (int i = 0; i < s.length; i++) {
      final code = s.codeUnitAt(i);
      if (PhoneticCostEngine.isTashkeel(code)) continue;
      if (code < 0x0621 || code > 0x06FF) continue;
      out.add(code);
    }
    return out;
  }

  /// True when [spoken] is a whole different word standing in for [ref]:
  /// word-sized speech whose consonant skeleton shares at most 34% with
  /// the expected word (counting acoustic confusions as shared, so ASR
  /// garble of a correct reading stays amber). Short reference words
  /// (skeleton < 4) never qualify: too little evidence to call a whole
  /// word definitely wrong. Speech containing the expected word (an
  /// inserted extra word before it) is not a substitution.
  bool _isWholeWordSubstitution(String ref, String spoken) {
    final r = _skeleton(ref);
    final s = _skeleton(spoken);
    if (r.length < 4 || s.length < 4) return false;
    if (s.length < r.length * 0.55) return false;
    if (s.length > r.length * 1.9) return false;
    return _skeletonSimilarity(ref, spoken) <= 0.34;
  }

  /// Fraction of the heard skeleton explained by [ref] in order. High
  /// coverage with low reference similarity means a lagging partial of
  /// the expected word, not a wrong word.
  double _skeletonCoverage(String spoken, String ref) {
    final r = _skeleton(ref);
    final s = _skeleton(spoken);
    if (r.isEmpty || s.isEmpty) return 0;
    return _skeletonSimilarity(ref, spoken) * r.length / s.length;
  }

  double _skeletonSimilarity(String ref, String spoken) {
    final r = _skeleton(ref);
    final s = _skeleton(spoken);
    if (r.isEmpty || s.isEmpty) return 0;
    // LCS with confusion-tolerant equality.
    final dp = List<int>.filled(s.length + 1, 0);
    for (int i = 1; i <= r.length; i++) {
      int prev = 0;
      for (int j = 1; j <= s.length; j++) {
        final tmp = dp[j];
        final bool eq = PhoneticCostEngine.getSubstitutionCost(
                s[j - 1], r[i - 1], config.acousticConfusionCost) <
            1.0;
        dp[j] = eq ? prev + 1 : max(dp[j], dp[j - 1]);
        prev = tmp;
      }
    }
    return dp[s.length] / r.length;
  }

  /// Speech actually aligned to word [w] in [result]'s trace, so a
  /// merged (wasl) match never presents the neighbouring word's speech
  /// as this word's heard evidence. Empty when the trace has no
  /// aligned speech for the word.
  String _heardForWord(int w, WordMatchResult result, String slicedAsr) {
    final int refStart = wordBoundaries[w];
    final int refEnd = wordBoundaries[w + 1];
    int lo = -1, hi = -1;
    for (final align in result.trace) {
      if (align.refIdx < refStart || align.refIdx >= refEnd) continue;
      if (align.predIdx < 0) continue;
      if (lo < 0 || align.predIdx < lo) lo = align.predIdx;
      if (align.predIdx > hi) hi = align.predIdx;
    }
    if (lo < 0 || hi < lo || lo >= slicedAsr.length) return '';
    return slicedAsr.substring(lo, min(hi + 1, slicedAsr.length));
  }

  void _commitVerdict(
    int w,
    WordMatchResult result,
    String slicedAsr,
    List<double> slicedTs, {
    int insertedSpeech = 0,
    bool capRedAtFrontier = false,
  }) {
    final verdict = _verdictTier(w, result, slicedAsr, insertedSpeech);
    var tier = verdict.tier;
    if (capRedAtFrontier && tier == 2) {
      // Stop-flush frontier: the recognizer may simply not have
      // emitted the word's tail yet, so a red built on a lagging
      // partial is capped at yellow unsure — unless the heard speech
      // is a strict whole-word substitution, which is definite.
      final int heardStart =
          min(result.leadingSkipped, slicedAsr.length);
      final int heardEnd = min(
          max(result.tokensConsumed, heardStart), slicedAsr.length);
      final String heard = slicedAsr.substring(heardStart, heardEnd);
      if (!_isWholeWordSubstitution(_getWordReference(w), heard)) {
        tier = 1;
      }
    }
    if (tier == 1) {
      final String heard = _heardForWord(w, result, slicedAsr);
      _commitUncertain(w, result,
          errorLetters: verdict.errorLetters,
          letterCount: verdict.letterCount,
          slicedTs: slicedTs,
          isHaraka: verdict.isHaraka,
          heard: heard.isEmpty ? null : heard);
      return;
    }
    if (tier == 2) {
      if (committedRedWords.contains(w)) return;
      committedRedWords.add(w);
      committedGreenWords.remove(w);
      debugLog(
        '❌ [RED-MISTAKE] Word $w (Ref: "${_getWordReference(w)}") '
        '-> ASR: "${result.cleanAsr}" (cost=${result.pathCost.toStringAsFixed(2)}, '
        'inserted=$insertedSpeech)',
      );
      onEvent(
        WordMatchedEvent(
          wordId: w,
          surahNumber: currentSurahNumber,
          score: max(0.0, 1.0 - result.pathCost),
          cleanAsr: _heardForWord(w, result, slicedAsr).isEmpty
              ? result.cleanAsr
              : _heardForWord(w, result, slicedAsr),
          isRed: true,
          isNeutral: false,
          expectedPhonemes: _getWordReference(w),
          startSec: slicedTs.isEmpty ? 0 : slicedTs.first,
          endSec: slicedTs.isEmpty ? 0 : slicedTs.last,
        ).toMap(),
      );
      if (w + 1 < wordBoundaries.length &&
          wordBoundaries[w + 1] - 1 < fullPhonemes.length) {
        lastMatchedPhoneme = fullPhonemes[wordBoundaries[w + 1] - 1];
      }
      return;
    }
    _commitGreen(w, result, slicedAsr, slicedTs);
  }

  /// Tentative flag: possible mistake or ASR mishearing. Advances like a
  /// commit (tracked with greens for reread clearing) but renders amber,
  /// never as a definitive red.
  void _commitUncertain(int w, WordMatchResult result,
      {List<int> errorLetters = const [],
      int letterCount = 0,
      List<double> slicedTs = const [],
      bool isHaraka = false,
      String? heard}) {
    if (committedGreenWords.contains(w) || committedRedWords.contains(w)) {
      return;
    }
    committedGreenWords.add(w);
    // [heard] overrides the match's cleanAsr when the match belongs to
    // a different (following) word: a skipped word's evidence is only
    // the speech attributable to it, possibly none. Never present the
    // next word's speech or reference as what was heard for this word.
    final String heardText = heard ?? result.cleanAsr;
    debugLog(
      '🟠 [TENTATIVE] Word $w (Ref: "${_getWordReference(w)}") '
      '-> ASR: "$heardText" (cost=${result.pathCost.toStringAsFixed(2)})',
    );
    onEvent(
      WordMatchedEvent(
        wordId: w,
        surahNumber: currentSurahNumber,
        score: max(0.0, 1.0 - result.pathCost),
        cleanAsr: heardText,
        isRed: false,
        isNeutral: false,
        isUncertain: true,
        errorLetters: errorLetters.isEmpty ? null : errorLetters,
        wordLetterCount: letterCount,
        expectedPhonemes: _getWordReference(w),
        startSec: slicedTs.isEmpty ? 0 : slicedTs.first,
        endSec: slicedTs.isEmpty ? 0 : slicedTs.last,
        isHaraka: isHaraka,
      ).toMap(),
    );
  }

  void _commitGreen(
    int w,
    WordMatchResult result,
    String slicedAsr,
    List<double> slicedTs,
  ) {
    if (committedGreenWords.contains(w)) return;
    committedGreenWords.add(w);
    committedRedWords.remove(w);

    // Tajweed evaluation
    List<Map<String, dynamic>>? tajweedErrors;
    if (isTajweed && result.trace.isNotEmpty) {
      final List<WordTajweedRule> expectedWordRules =
          (surahWordRules != null && w < surahWordRules!.length)
              ? surahWordRules![w]
              : const [];

      final errors = ErrorExplainer.evaluatePreAlignedWords(
        alignments: result.trace,
        fullPhonemes: fullPhonemes,
        wordBoundaries: wordBoundaries,
        currentAsrText: slicedAsr,
        trackingTimestamps: slicedTs,
        bestAsrStartIdx: 0,
        targetCharCursor: 0,
        startWordId: w,
        nextWordId: w + 1,
        totalAyahWords: max(1, _wordCount),
        expectedWordRules: expectedWordRules,
        config: config,
      );
      if (errors.containsKey(w)) {
        tajweedErrors = errors[w]!.map((e) => e.toMap()).toList();
      }
    }

    final String refText = _getWordReference(w);
    debugLog(
      '✅ [GREEN] Word $w (Ref: "$refText") -> ASR: "${result.cleanAsr}" (cost=${result.pathCost.toStringAsFixed(2)})',
    );

    onEvent(
      WordMatchedEvent(
        wordId: w,
        surahNumber: currentSurahNumber,
        score: max(0.0, 1.0 - result.pathCost),
        cleanAsr: result.cleanAsr,
        isRed: false,
        isNeutral: false,
        tajweedErrors: tajweedErrors,
      ).toMap(),
    );

    if (w + 1 < wordBoundaries.length &&
        wordBoundaries[w + 1] - 1 < fullPhonemes.length) {
      lastMatchedPhoneme = fullPhonemes[wordBoundaries[w + 1] - 1];
    }
  }

  void _commitRed(int w, int matchedWordIndex, {String heard = ''}) {
    if (committedRedWords.contains(w) || committedGreenWords.contains(w)) {
      return;
    }
    committedRedWords.add(w);

    final String refText = _getWordReference(w);

    debugLog(
      '❌ [RED] Word $w (Ref: "$refText") heard: "$heard" '
      '(lookahead matched Word $matchedWordIndex)',
    );

    onEvent(
      WordMatchedEvent(
        wordId: w,
        surahNumber: currentSurahNumber,
        score: 0.0,
        // Heard is only ever speech actually attributed to this word.
        // Never fabricate it from the next expected reference: an
        // empty heard with a red verdict downgrades to yellow in the
        // UI evidence rule instead of showing invented evidence.
        cleanAsr: heard,
        isRed: true,
        isNeutral: false,
        expectedPhonemes: refText,
      ).toMap(),
    );
  }

  String _getWordReference(int w) {
    if (w < 0 || w >= _wordCount) return "";
    final start = wordBoundaries[w];
    final end = (w + 1 < wordBoundaries.length)
        ? wordBoundaries[w + 1]
        : fullPhonemes.length;
    return fullPhonemes.substring(start, min(end, fullPhonemes.length));
  }

  bool _isValidMerge(
    WordMatchResult result,
    int startW,
    int endW,
    String asrText,
  ) {
    if (startW == endW) return true;

    // The merge feature is specifically for Idgham, Iqlab, Wasl, etc., which happen at the BOUNDARIES.
    for (int w = startW; w <= endW; w++) {
      final int refStart = wordBoundaries[w];
      final int refEnd = (w + 1 < wordBoundaries.length)
          ? wordBoundaries[w + 1]
          : fullPhonemes.length;
      final int wordLen = refEnd - refStart;

      final int forgiveStart = (w > startW) ? min(2, wordLen ~/ 3) : 0;
      final int forgiveEnd = (w < endW) ? min(2, wordLen ~/ 3) : 0;

      final int coreStart = refStart + forgiveStart;
      final int coreEnd = refEnd - forgiveEnd;
      final int coreLen = coreEnd - coreStart;

      if (coreLen <= 0) continue;

      double coreCost = 0.0;

      for (final align in result.trace) {
        if (align.refIdx >= coreStart && align.refIdx < coreEnd) {
          if (align.opType == 'delete') {
            coreCost += config.standardDeletionCost;
          } else if (align.opType == 'replace') {
            if (align.predIdx >= 0 &&
                align.refIdx >= 0 &&
                align.predIdx < asrText.length) {
              final int asrCode = asrText.codeUnitAt(align.predIdx);
              final int refCode = fullPhonemes.codeUnitAt(align.refIdx);
              coreCost +=
                  PhoneticCostEngine.getSubstitutionCost(asrCode, refCode);
            } else {
              coreCost += config.standardInsertionCost;
            }
          }
        }
      }

      if ((coreCost / coreLen) > config.defaultMaxPathCost) {
        return false;
      }
    }
    return true;
  }
}
