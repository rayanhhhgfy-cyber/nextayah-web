import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

// Whole-Quran calibration: correct reading must not false-flag red
// anywhere in the mushaf, under realistic ASR noise, and the last word
// must receive a verdict when recitation stops (flushPending).

Map<int, List<String>> loadSurahs() {
  final data = jsonDecode(File(
          'packages/recite_quran/assets/model/ordered_quran_phonemes.json')
      .readAsStringSync()) as Map<String, dynamic>;
  final verses = data['verses'] as Map<String, dynamic>;
  final surahs = <int, List<String>>{};
  for (final e in verses.entries) {
    final surah = int.parse(e.key.split(':')[0]);
    final words = ((e.value as Map)['aya_phonemes_list'] as List)
        .map((w) => w as String)
        .toList();
    surahs.putIfAbsent(surah, () => []).addAll(words);
  }
  return surahs;
}

class Run {
  final events = <Map<String, dynamic>>[];
  late final DictationSequencer seq;
  Run(List<String> words, int surah) {
    final bounds = <int>[0];
    var c = 0;
    for (final w in words) {
      c += w.length;
      bounds.add(c);
    }
    seq = DictationSequencer(events.add);
    seq.updateConfig(const TrackerConfig(
        enableAutoReanchor: true, reanchorStallThreshold: 36));
    seq.setSurahReference(SetSurahReferenceCommand(
      fullPhonemes: words.join(''),
      boundaries: bounds,
      surahNumber: surah,
      forceClear: true,
    ));
  }
  void feed(String text) => seq.syncStream(SyncStreamCommand(
      asrText: text,
      timestamps: List.filled(text.length, 0.0),
      isNewSegment: false));
  Set<int> get reds => events
      .where((m) => m['event'] == 'highlight' && m['is_red'] == true)
      .map((m) => m['word_id'] as int)
      .toSet();
  Set<int> get tentative => events
      .where((m) => m['event'] == 'highlight' && m['is_uncertain'] == true)
      .map((m) => m['word_id'] as int)
      .toSet();
}

/// Deterministic ASR-like noise on a correct reading: known acoustic
/// confusions, harakat swaps, madd shortening, shaddah single-emission.
String asrNoise(String text) {
  const confusions = {
    'ص': 'س', 'ط': 'ت', 'ق': 'ك', 'ث': 'س', 'ح': 'ه',
    'ع': 'ء', 'ظ': 'ض', 'ذ': 'د', 'خ': 'غ', 'ج': 'ش',
  };
  final out = StringBuffer();
  final chars = text.split('');
  for (var i = 0; i < chars.length; i++) {
    var ch = chars[i];
    // Collapse madd repeats (ااا -> اا, ۦۦۦۦ -> ۦۦ) and shaddah doubles.
    if (i > 0 && ch == chars[i - 1] && (i < 2 || chars[i - 2] != ch)) {
      if ('اوۥۦي'.contains(ch)) continue;
    }
    if (i % 7 == 3 && confusions.containsKey(ch)) ch = confusions[ch]!;
    if (ch == 'َ' && i % 11 == 5) ch = 'ُ';
    if (ch == 'ِ' && i % 13 == 6) ch = 'َ';
    out.write(ch);
  }
  return out.toString();
}

void main() {
  final surahs = loadSurahs();

  test('exact correct reading: zero reds across all 114 surahs', () {
    var totalWords = 0;
    for (var s = 1; s <= 114; s++) {
      final words = surahs[s]!;
      totalWords += words.length;
      final run = Run(words, s);
      // Feed ayah-sized cumulative chunks like a streaming recognizer.
      var spoken = '';
      for (var i = 0; i < words.length; i += 8) {
        spoken += words.skip(i).take(8).join('');
        run.feed(spoken);
      }
      run.seq.flushPending();
      expect(run.reds, isEmpty, reason: 'surah $s false reds ${run.reds}');
      expect(run.seq.targetWordCursor, words.length,
          reason: 'surah $s cursor ${run.seq.targetWordCursor}/${words.length}');
    }
    expect(totalWords, greaterThan(77000));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('noisy correct reading: red rate near zero, tracking completes', () {
    var totalReds = 0, totalTentative = 0, totalWords = 0, completed = 0;
    for (var s = 1; s <= 114; s++) {
      final words = surahs[s]!;
      totalWords += words.length;
      final run = Run(words, s);
      var spoken = '';
      for (var i = 0; i < words.length; i += 8) {
        spoken += asrNoise(words.skip(i).take(8).join(''));
        run.feed(spoken);
      }
      run.seq.flushPending();
      totalReds += run.reds.length;
      totalTentative += run.tentative.length;
      if (run.seq.targetWordCursor >= words.length - 1) completed++;
    }
    // ignore: avoid_print
    print('noisy whole-Quran: words=$totalWords reds=$totalReds '
        'tentative=$totalTentative surahsCompleted=$completed/114');
    expect(totalReds / totalWords, lessThan(0.005),
        reason: 'false-red rate must stay under 0.5% of words');
    expect(completed, greaterThan(105));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('streaming lag: word-by-word partials do not false-flag', () {
    for (final s in [1, 36, 55, 78, 112]) {
      final words = surahs[s]!;
      final run = Run(words, s);
      var spoken = '';
      for (final w in words) {
        // Recognizer emits the word in two partial instalments.
        final half = w.length ~/ 2;
        run.feed(spoken + w.substring(0, half));
        spoken += w;
        run.feed(spoken);
      }
      run.seq.flushPending();
      expect(run.reds, isEmpty, reason: 'surah $s streaming reds');
      expect(run.seq.targetWordCursor, words.length);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('stop flush gives last word a verdict (green and red)', () {
    final words = surahs[112]!;
    // Correct last word, final phoneme lagging (not yet emitted).
    final ok = Run(words, 112);
    final full = words.join('');
    ok.feed(full.substring(0, full.length - 1));
    ok.seq.flushPending();
    expect(ok.seq.targetWordCursor, words.length);
    expect(ok.reds, isNot(contains(words.length - 1)));

    // Badly wrong last word.
    final bad = Run(words, 112);
    bad.feed(words.sublist(0, words.length - 1).join('') + 'خخخخخخ');
    bad.seq.flushPending();
    final flagged = {...bad.reds, ...bad.tentative};
    expect(flagged, contains(words.length - 1),
        reason: 'last word must get a verdict on stop');
  });

  test('wrong harakat on 2+ letters flags amber, correct stays green', () {
    // Al-Fatiha words; swap every fatha<->damma, kasra->fatha.
    final words = surahs[1]!;
    String swapVowels(String t) => t
        .replaceAll('َ', '\uE000')
        .replaceAll('ُ', 'َ')
        .replaceAll('\uE000', 'ُ')
        .replaceAll('ِ', 'َ');
    final bad = Run(words, 1);
    bad.feed(swapVowels(words.join('')));
    bad.seq.flushPending();
    expect(bad.tentative.length, greaterThan(3),
        reason: 'harakat mistakes must flag: ${bad.tentative}');
    final ok = Run(words, 1);
    ok.feed(words.join(''));
    ok.seq.flushPending();
    expect(ok.tentative, isEmpty);
    expect(ok.reds, isEmpty);
  });
}
