// v34 false-yellow measurement. Correct reading under realistic ASR
// noise must be overwhelmingly green; genuine errors must still flag.
// Noise models are deterministic (seeded) so before/after is comparable.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

Map<int, List<String>> loadSurahs() {
  final data = jsonDecode(File(
          'packages/recite_quran/assets/model/ordered_quran_phonemes.json')
      .readAsStringSync()) as Map<String, dynamic>;
  final verses = data['verses'] as Map<String, dynamic>;
  final surahs = <int, List<String>>{};
  for (final e in verses.entries) {
    final surah = int.parse(e.key.split(':')[0]);
    surahs.putIfAbsent(surah, () => []).addAll(
        ((e.value as Map)['aya_phonemes_list'] as List)
            .map((w) => w as String));
  }
  return surahs;
}

class Run {
  final events = <Map<String, dynamic>>[];
  late final DictationSequencer seq;
  final int wordCount;
  Run(List<String> words, int surah, {int startWord = 0})
      : wordCount = words.length {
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
      startGlobalWord: startWord,
    ));
  }

  /// Feed cumulative ASR text in small streaming instalments, like the
  /// live recognizer partials on the phone.
  void feedStream(String text, {int chunk = 5}) {
    for (var i = chunk; i < text.length; i += chunk) {
      final part = text.substring(0, i);
      seq.syncStream(SyncStreamCommand(
          asrText: part,
          timestamps: List.filled(part.length, 0.0),
          isNewSegment: false));
    }
    seq.syncStream(SyncStreamCommand(
        asrText: text,
        timestamps: List.filled(text.length, 0.0),
        isNewSegment: false));
    seq.flushPending();
  }

  /// Final painted state per word (last verdict wins, neutrals clear).
  Map<int, String> get finalState {
    final state = <int, String>{};
    for (final m in events.where((m) => m['event'] == 'highlight')) {
      final w = m['word_id'] as int;
      if (m['is_neutral'] == true) {
        state.remove(w);
      } else if (m['is_red'] == true &&
          (m['clean_asr'] as String? ?? '').isNotEmpty) {
        state[w] = 'red';
      } else if (m['is_red'] == true || m['is_uncertain'] == true) {
        // Evidence-less red downgrades to yellow in the UI rule.
        state[w] = (m['is_haraka'] == true) ? 'purple' : 'yellow';
      } else {
        state[w] = 'green';
      }
    }
    return state;
  }

  ({int green, int yellow, int purple, int red, int none}) get tally {
    final s = finalState;
    int n(String v) => s.values.where((x) => x == v).length;
    return (
      green: n('green'),
      yellow: n('yellow'),
      purple: n('purple'),
      red: n('red'),
      none: wordCount - s.length
    );
  }
}

const _consonants = 'بتثجحخدذرزسشصضطظعغفقكلمنه';
const _tashkeel = 'َُِ';

/// Realistic phone-mic ASR noise on a CORRECT reading, seeded:
/// - acoustic-confusion substitutions (cheap in the cost engine)
/// - hard substitutions to an unrelated consonant (model mishearing)
/// - consonant deletions (CTC drop), madd shortening, shaddah collapse
/// - harakat swaps, occasional inserted phoneme
String noisyCorrect(String text, int seed,
    {double hardSub = 0.020,
    double deletion = 0.015,
    double confusion = 0.030,
    double vowelSwap = 0.060,
    double insertion = 0.006}) {
  const confusions = {
    'ص': 'س', 'ط': 'ت', 'ق': 'ك', 'ث': 'س', 'ح': 'ه',
    'ع': 'ء', 'ظ': 'ض', 'ذ': 'د', 'خ': 'غ', 'ج': 'ش',
    'س': 'ز', 'ن': 'م', 'م': 'ن', 'ل': 'ر', 'ب': 'م',
  };
  final rng = Random(seed);
  final out = StringBuffer();
  final chars = text.split('');
  for (var i = 0; i < chars.length; i++) {
    var ch = chars[i];
    // Madd / shaddah single-emission collapse.
    if (i > 0 && ch == chars[i - 1] && (i < 2 || chars[i - 2] != ch)) {
      if ('اوۥۦي'.contains(ch) || rng.nextDouble() < 0.7) continue;
    }
    final isCons = _consonants.contains(ch);
    if (isCons) {
      final r = rng.nextDouble();
      if (r < deletion) continue;
      if (r < deletion + hardSub) {
        ch = _consonants[rng.nextInt(_consonants.length)];
      } else if (r < deletion + hardSub + confusion &&
          confusions.containsKey(ch)) {
        ch = confusions[ch]!;
      }
    } else if (_tashkeel.contains(ch) && rng.nextDouble() < vowelSwap) {
      ch = _tashkeel[rng.nextInt(3)];
    }
    out.write(ch);
    if (rng.nextDouble() < insertion) {
      out.write(_consonants[rng.nextInt(_consonants.length)]);
    }
  }
  return out.toString();
}

void main() {
  final surahs = loadSurahs();
  // Representative spread: short, medium, long surahs.
  const sample = [1, 2, 18, 36, 55, 67, 78, 87, 112, 114];

  test('MEASURE correct reading: exact + noisy false-yellow/red', () {
    final results = <String, ({int words, int yellow, int purple, int red})>{};
    for (final mode in ['exact', 'mild', 'realistic', 'harsh']) {
      var words = 0, green = 0, yellow = 0, purple = 0, red = 0, none = 0;
      for (final s in sample) {
        // Cap the long surahs so the measurement stays fast.
        final ws = surahs[s]!.take(400).toList();
        final run = Run(ws, s);
        final spoken = switch (mode) {
          'exact' => ws.join(''),
          'mild' => noisyCorrect(ws.join(''), 1000 + s,
              hardSub: 0.008, deletion: 0.006, vowelSwap: 0.03),
          'harsh' => noisyCorrect(ws.join(''), 3000 + s,
              hardSub: 0.035, deletion: 0.025, vowelSwap: 0.10),
          _ => noisyCorrect(ws.join(''), 2000 + s),
        };
        run.feedStream(spoken);
        final t = run.tally;
        words += ws.length;
        green += t.green;
        yellow += t.yellow;
        purple += t.purple;
        red += t.red;
        none += t.none;
      }
      String pct(int n) => (100 * n / words).toStringAsFixed(2);
      // ignore: avoid_print
      print('MEASURE $mode: words=$words green=${pct(green)}% '
          'yellow=${pct(yellow)}% purple=${pct(purple)}% '
          'red=${pct(red)}% none=${pct(none)}%');
      results[mode] =
          (words: words, yellow: yellow, purple: purple, red: red);
    }
    final exact = results['exact']!;
    expect(exact.yellow + exact.purple + exact.red, 0,
        reason: 'exact correct reading must paint no yellow/red');
    final realistic = results['realistic']!;
    expect(realistic.yellow / realistic.words, lessThan(0.06),
        reason: 'false-yellow on correct reading must stay under 6%');
    expect(realistic.red / realistic.words, lessThan(0.005),
        reason: 'false-red on correct reading must stay under 0.5%');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('MEASURE genuine errors still flag', () {
    final words = surahs[1]!;
    // Whole-word substitution at word 5 (العالمين -> unrelated word).
    final sub = Run(words, 1);
    sub.feedStream(words.sublist(0, 5).join('') +
        'خخخخخخخ' +
        words.sublist(6).join(''));
    // ignore: avoid_print
    print('MEASURE whole-word substitution state=${sub.finalState[5]}');
    expect(sub.finalState[5], 'red',
        reason: 'genuine whole-word substitution must stay red');

    // Single mid-word letter substitution in a long word (المستقيم):
    // replace a core consonant with an unrelated one.
    final ws = surahs[36]!.take(140).toList();
    var flagged = 0, tried = 0;
    for (var w = 0; w < ws.length; w += 2) {
      final ref = ws[w];
      // Pick a mid-word consonant position.
      // A clearly-heard wrong letter: a lone consonant (not inside a
      // shaddah/ghunna repeat cluster, where one substituted repeat
      // is absorbed by its neighbours, and not a ح/غ whose خ hearing
      // is an acoustic confusion). Those absorbed cases are a known
      // detection limit, measured separately in the report.
      final consIdx = <int>[
        for (var i = 1; i < ref.length - 1; i++)
          if (_consonants.contains(ref[i]) &&
              ref[i] != 'ح' &&
              ref[i] != 'غ' &&
              ref[i - 1] != ref[i] &&
              ref[i + 1] != ref[i])
            i
      ];
      if (consIdx.length < 3) continue;
      final pos = consIdx[consIdx.length ~/ 2];
      final wrong = ref[pos] == 'خ' ? 'ز' : 'خ';
      final spoken = ws.sublist(0, w).join('') +
          ref.replaceRange(pos, pos + 1, wrong) +
          ws.sublist(w + 1).join('');
      final run = Run(ws, 36);
      run.feedStream(spoken);
      tried++;
      final st = run.finalState[w];
      if (st == 'yellow' || st == 'red' || st == 'purple') { flagged++; } else { print('MISS single-letter w=$w ref=$ref pos=$pos state=$st'); }
    }
    // ignore: avoid_print
    print('MEASURE single-letter substitution flagged $flagged/$tried');
    expect(flagged / tried, greaterThan(0.85),
        reason: 'genuine single-letter errors must mostly still flag');

    // Two wrong harakat in one word -> purple/yellow flag.
    final haraka = Run(const ['بَسَمَ', 'الرحمن', 'الرحيم'], 1);
    haraka.feedStream('بُسُمَ' + 'الرحمن' + 'الرحيم');
    // ignore: avoid_print
    print('MEASURE harakat state=${haraka.finalState[0]}');
    expect(haraka.finalState[0], 'purple');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
