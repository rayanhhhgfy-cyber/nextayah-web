import 'dart:async';

import 'package:flutter/foundation.dart';

import 'highlighting_controller.dart';

/// Hifz (blur / hidden-words) "peek" state + confirmed-mistake counting.
///
/// Peek is purely presentational: it never writes verdicts or highlight
/// state. It only tells the mushaf / verse-list paint paths "treat this
/// one word (or this whole ayah) as visible for a few seconds", then
/// auto re-hides. Tapping peek-word again while a word is revealed
/// sneaks the *next* hidden word instead, so repeated taps walk forward.
class HifzPeek {
  HifzPeek._();
  static final HifzPeek instance = HifzPeek._();

  static const Duration wordRevealDuration = Duration(seconds: 3);
  static const Duration ayahRevealDuration = Duration(seconds: 6);

  /// Currently revealed target; `word == null` means the whole ayah.
  final ValueNotifier<({int surah, int ayah, int? word})?> reveal =
      ValueNotifier(null);

  Timer? _timer;

  bool get isActive => reveal.value != null;

  bool isRevealed(int surah, int ayah, int wordIndex) {
    final r = reveal.value;
    if (r == null || r.surah != surah || r.ayah != ayah) return false;
    return r.word == null || r.word == wordIndex;
  }

  void peekWord(int surah, int ayah, int wordIndex,
      {Duration duration = wordRevealDuration}) {
    _show((surah: surah, ayah: ayah, word: wordIndex), duration);
  }

  void peekAyah(int surah, int ayah, {Duration duration = ayahRevealDuration}) {
    _show((surah: surah, ayah: ayah, word: null), duration);
  }

  void _show(({int surah, int ayah, int? word}) target, Duration duration) {
    _timer?.cancel();
    reveal.value = target;
    _timer = Timer(duration, clear);
  }

  void clear() {
    _timer?.cancel();
    _timer = null;
    if (reveal.value != null) reveal.value = null;
  }

  /// First still-hidden (unread, no verdict yet) word at or after the
  /// recitation coordinate, scanning forward within the current surah.
  /// [after] skips everything up to and including that word, which is how
  /// repeated peek taps advance. Returns null when nothing ahead is hidden.
  static ({int surah, int ayah, int word})? nextHiddenWord(
    HighlightingController controller, {
    ({int surah, int ayah, int word})? after,
  }) {
    final surah = controller.targetSurah;
    if (!QuranMetadata.isValidSurah(surah)) return null;
    final startAyah = after?.ayah ?? controller.activeAyah.value ?? 1;
    final ayahCount = QuranMetadata.getAyahCount(surah);
    for (int ayah = startAyah.clamp(1, ayahCount); ayah <= ayahCount; ayah++) {
      final verse = controller.repository.getVerse(surah, ayah);
      if (verse == null) continue;
      final startWord =
          (after != null && ayah == after.ayah) ? after.word + 1 : 0;
      for (int w = startWord; w < verse.uthmaniWords.length; w++) {
        if (controller.getWordStatus(ayah, w, surah: surah) == null) {
          return (surah: surah, ayah: ayah, word: w);
        }
      }
    }
    return null;
  }

  /// Reveal the next hidden word (or the one after the currently
  /// revealed word, on repeated taps). False when nothing is hidden ahead.
  bool peekNextWord(HighlightingController controller) {
    final r = reveal.value;
    final after = (r != null && r.word != null)
        ? (surah: r.surah, ayah: r.ayah, word: r.word!)
        : null;
    final next = nextHiddenWord(controller, after: after) ??
        (after == null ? null : nextHiddenWord(controller));
    if (next == null) return false;
    peekWord(next.surah, next.ayah, next.word);
    return true;
  }

  /// Reveal the whole ayah containing the next hidden word (or the ayah
  /// after the currently revealed one, on repeated taps).
  bool peekNextAyah(HighlightingController controller) {
    final r = reveal.value;
    ({int surah, int ayah, int word})? next;
    if (r != null && r.word == null) {
      next = nextHiddenWord(controller,
          after: (surah: r.surah, ayah: r.ayah, word: 1 << 20));
    }
    next ??= nextHiddenWord(controller);
    if (next == null) return false;
    peekAyah(next.surah, next.ayah);
    return true;
  }
}

/// Confirmed-mistake classification, matching the paint paths exactly
/// (mushaf_overlays / verse_row): red = status 3 (definitely wrong word),
/// purple = status 2 (tajweed) or status 5 with a harakat mistake.
/// Amber/uncertain (status 5, non-harakat) is NOT a confirmed mistake
/// and is never counted.
enum MistakeKind { red, purple }

MistakeKind? classifyMistake(int? status, {required bool isHaraka}) {
  if (status == 3) return MistakeKind.red;
  if (status == 2) return MistakeKind.purple;
  if (status == 5 && isHaraka) return MistakeKind.purple;
  return null;
}

/// Packed keys of confirmed mistakes in [surah], split red / purple.
/// Derived from existing controller getters only — no verdict logic here.
/// Callers snapshot this at session start as a baseline and subtract, so
/// leftovers from before the session start point never inflate the count
/// and the counter resets per session / surah.
({Set<int> red, Set<int> purple}) mistakeKeysInSurah(
  HighlightingController controller,
  int surah,
) {
  final red = <int>{};
  final purple = <int>{};
  if (!QuranMetadata.isValidSurah(surah)) return (red: red, purple: purple);
  final ayahCount = QuranMetadata.getAyahCount(surah);
  for (int ayah = 1; ayah <= ayahCount; ayah++) {
    if (!controller.hasAyahHighlights(surah, ayah)) continue;
    final verse = controller.repository.getVerse(surah, ayah);
    if (verse == null) continue;
    for (int w = 0; w < verse.uthmaniWords.length; w++) {
      final status = controller.getWordStatus(ayah, w, surah: surah);
      if (status == null) continue;
      final kind = classifyMistake(
        status,
        isHaraka: status == 5 && controller.isHarakaWord(surah, ayah, w),
      );
      if (kind == MistakeKind.red) {
        red.add(QuranCoordinate.packWordKey(surah, ayah, w));
      } else if (kind == MistakeKind.purple) {
        purple.add(QuranCoordinate.packWordKey(surah, ayah, w));
      }
    }
  }
  return (red: red, purple: purple);
}
