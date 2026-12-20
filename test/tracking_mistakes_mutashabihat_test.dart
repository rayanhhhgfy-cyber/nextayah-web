import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

// Distinct synthetic phoneme words (no spaces), Fatiha-like skeletons.
const words = [
  'الرحمن', 'الرحيم', 'الحمد', 'لله', 'رب', 'العالمين', 'مالك', 'يوم',
  'الدين', 'اياك', 'نعبد', 'واياك', 'نستعين', 'اهدنا', 'الصراط', 'المستقيم',
];

DictationSequencer makeSeq(List<Map<String, dynamic>> events,
    {List<String> ws = words, bool tajweed = false, int stall = 36}) {
  final bounds = <int>[0];
  var c = 0;
  for (final w in ws) {
    c += w.length;
    bounds.add(c);
  }
  final seq = DictationSequencer(events.add);
  seq.updateConfig(
      TrackerConfig(enableAutoReanchor: true, reanchorStallThreshold: stall));
  seq.setSurahReference(SetSurahReferenceCommand(
    fullPhonemes: ws.join(''),
    boundaries: bounds,
    surahNumber: 1,
    isTajweed: tajweed,
    forceClear: true,
  ));
  return seq;
}

void feed(DictationSequencer seq, String text) {
  seq.syncStream(SyncStreamCommand(
    asrText: text,
    timestamps: List.filled(text.length, 0.0),
    isNewSegment: false,
  ));
}

Set<int> reds(List<Map<String, dynamic>> e) => e
    .where((m) => m['event'] == 'highlight' && m['is_red'] == true)
    .map((m) => m['word_id'] as int)
    .toSet();
Set<int> tentative(List<Map<String, dynamic>> e) => e
    .where((m) => m['event'] == 'highlight' && m['is_uncertain'] == true)
    .map((m) => m['word_id'] as int)
    .toSet();
Set<int> greens(List<Map<String, dynamic>> e) => e
    .where((m) =>
        m['event'] == 'highlight' &&
        m['is_red'] != true &&
        m['is_neutral'] != true &&
        m['is_uncertain'] != true)
    .map((m) => m['word_id'] as int)
    .toSet();

void main() {
  group('mistake tracking', () {
    test('substituted letters inside a long word flag yellow unsure, still advance', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // العالمين said with two wrong consonants, then مالك correct.
      feed(seq, words.sublist(0, 5).join('') + 'الخاخمين' + words[6]);
      // Final calibration: red only when definitely wrong; two wrong
      // consonants in a long word = yellow (unsure), not red.
      expect(reds(events), isNot(contains(5)));
      expect(tentative(events), contains(5),
          reason: 'word with substituted consonants must not pass green');
      expect(greens(events), contains(6));
      expect(seq.targetWordCursor, 7);
    });

    test('single wrong final consonant is tentative, not false-red', () {
      // One hard discrepancy is indistinguishable from one ASR mishearing
      // on correct reading, so it flags amber; flush on stop finalizes it.
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 15).join('') + 'المستقيخ');
      seq.flushPending();
      expect(reds(events), isNot(contains(15)));
      expect(tentative(events), contains(15));
    });

    test('two wrong consonants in long word flag yellow, not red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 15).join('') + 'المستخيخ');
      seq.flushPending();
      expect(reds(events), isNot(contains(15)));
      expect(tentative(events), contains(15));
    });

    test('correct recitation with acoustic-confusion noise stays green', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // الصراط heard with س for ص (known acoustic confusion), rest exact.
      feed(seq, words.sublist(0, 14).join('') + 'السراط' + words[15]);
      expect(reds(events), isEmpty,
          reason: 'normal ASR confusion must not false-flag');
      expect(seq.targetWordCursor, 16);
    });

    test('dropped three words flags all three yellow unsure, not red', () {
      // Absent speech has no per-word heard evidence: omission and ASR
      // drop/lag look identical, so red would be a false accusation.
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + words[4] + words[5]);
      expect(reds(events), isEmpty);
      expect(tentative(events), containsAll([1, 2, 3]));
      expect(greens(events), containsAll([0, 4, 5]));
      expect(seq.targetWordCursor, 6);
    });

    test('skipped ayah segment (4 words) flags yellow, resumes tracking', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + words[5] + words[6] + words[7]);
      expect(reds(events), isEmpty);
      expect(tentative(events), containsAll([1, 2, 3, 4]));
      expect(seq.targetWordCursor, 8);
    });

    test('extra inserted word does not paint correct words yellow', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + 'خخخخخ' + words[1] + words[2]);
      // Correctly-read words after inserted speech stay green: inserted
      // speech alone is not a mistake in the following word.
      expect(reds(events), isEmpty);
      expect(seq.targetWordCursor, greaterThanOrEqualTo(3));
    });

    test('partial prefix then wrong completion flags amber promptly', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // Start الرحمن correctly, finish it wrong, then الرحيم correct.
      // Two wrong letters of six do not dominate the word, so this is
      // yellow unsure with red error letters, not whole-word red.
      feed(seq, 'الرح');
      feed(seq, 'الرحخخخ' + words[1]);
      expect(reds(events), isNot(contains(0)));
      expect(tentative(events), contains(0),
          reason: 'wrong completion after correct prefix must flag');
      expect(greens(events), contains(1));
      expect(seq.targetWordCursor, 2);
    });

    test('whole wrong word then correct words flags whole word red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + 'زززززز' + words[2] + words[3]);
      // A whole different word in place of الرحيم, then clean following
      // words: whole-word substitution = red, not amber.
      expect(reds(events), contains(1));
      expect(tentative(events), isNot(contains(1)));
      expect(seq.targetWordCursor, 4);
    });

    test('garbled-but-similar word stays amber, not red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // الرحيم heard with confusable consonants only (ح->ه), then correct.
      feed(seq, words[0] + 'الهيم' + words[2] + words[3]);
      expect(reds(events), isNot(contains(1)),
          reason: 'acoustic-confusion garble must not false-red');
      expect(seq.targetWordCursor, greaterThanOrEqualTo(3));
    });

    test('single wrong letter reports its letter position', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 15).join('') + 'المستقيخ');
      seq.flushPending();
      final ev = events.lastWhere(
          (m) => m['word_id'] == 15 && m['is_uncertain'] == true);
      // المستقيم: final م is consonant position 7 of 8.
      expect(ev['error_letters'], contains(7));
      expect(ev['word_letter_count'], 8);
    });
  });

  group('mutashabihat protection', () {
    // Ar-Rahman-like structure: ayah, refrain, ayah, refrain, ayah.
    const refrain = ['فباي', 'الاء', 'ربكما', 'تكذبان'];
    const surah = [
      'خلق', 'الانسان', 'علمه', 'البيان', // ayah A (0-3)
      ...refrain, // refrain 1 (4-7)
      'الشمس', 'والقمر', 'بحسبان', 'والنجم', // ayah B (8-11)
      ...refrain, // refrain 2 (12-15)
      'والسماء', 'رفعها', 'ووضع', 'الميزان', // ayah C (16-19)
    ];

    test('reciting refrain at first occurrence does not jump to second', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, ws: surah, stall: 18);
      feed(seq, surah.sublist(0, 8).join(''));
      expect(seq.targetWordCursor, 8,
          reason: 'cursor must stay after first refrain, not jump ahead');
      expect(greens(events), containsAll([4, 5, 6, 7]));
      expect(greens(events).intersection({12, 13, 14, 15}), isEmpty);
    });

    test('ambiguous refrain alone never reanchors to a later refrain', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, ws: surah, stall: 18);
      // Cursor at ayah A; user says only the refrain (ambiguous: it occurs
      // twice). Tracker may flag the skipped ayah or wait, but must not
      // silently land on the second refrain.
      feed(seq, refrain.join(''));
      expect(seq.targetWordCursor, lessThan(12),
          reason: 'must not jump to second refrain on ambiguous speech');
      expect(greens(events).intersection({12, 13, 14, 15}), isEmpty);
    });

    test('slipping into later similar ayah wording is flagged, not followed silently',
        () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, ws: surah, stall: 18);
      feed(seq, surah.sublist(0, 4).join(''));
      expect(seq.targetWordCursor, 4);
      // User slips: instead of refrain 1, says ayah C wording (far ahead).
      feed(seq, surah.sublist(0, 4).join('') + surah.sublist(16, 20).join(''));
      final jumpedSilently = seq.targetWordCursor >= 16 &&
          reds(events).isEmpty &&
          tentative(events).isEmpty;
      expect(jumpedSilently, isFalse,
          reason: 'divergence into similar/later wording must flag '
              '(yellow unsure without per-word evidence) or refuse');
    });

    test('skipping to a repeated refrain word needs following confirmation',
        () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, ws: surah, stall: 18);
      // At ayah B start (8). Say only تكذبان (refrain tail, repeats at 7/15):
      // alone it must not commit a skip jump.
      seq.jumpToWord(const JumpToWordCommand(globalWordIndex: 8));
      feed(seq, 'تكذبان');
      expect(seq.targetWordCursor, 8,
          reason: 'single repeated word must not move the cursor');
    });
  });
}
