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
    test('substituted letters inside a word flag it red, still advance', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // العالمين said with two wrong consonants, then مالك correct.
      feed(seq, words.sublist(0, 5).join('') + 'الخاخمين' + words[6]);
      expect(reds(events), contains(5),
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

    test('two wrong consonants still flag red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 15).join('') + 'المستخيخ');
      seq.flushPending();
      expect(reds(events), contains(15));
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

    test('dropped three words flags all three red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + words[4] + words[5]);
      expect(reds(events), containsAll([1, 2, 3]));
      expect(greens(events), containsAll([0, 4, 5]));
      expect(seq.targetWordCursor, 6);
    });

    test('skipped ayah segment (4 words) flags reds, resumes tracking', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + words[5] + words[6] + words[7]);
      expect(reds(events), containsAll([1, 2, 3, 4]));
      expect(seq.targetWordCursor, 8);
    });

    test('extra inserted word is flagged, not silently absorbed', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + 'خخخخخ' + words[1] + words[2]);
      expect(tentative(events), isNotEmpty,
          reason: 'inserted extra speech must surface as a tentative flag');
      expect(seq.targetWordCursor, greaterThanOrEqualTo(3));
    });

    test('partial prefix then wrong completion flags red promptly', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // Start الرحمن correctly, finish it wrong, then الرحيم correct.
      feed(seq, 'الرح');
      feed(seq, 'الرحخخخ' + words[1]);
      expect(reds(events), contains(0),
          reason: 'wrong completion after correct prefix must flag');
      expect(greens(events), contains(1));
      expect(seq.targetWordCursor, 2);
    });

    test('wrong word then correct words does not stall tracking', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + 'زززززز' + words[2] + words[3]);
      // Attempted-but-unmatched speech is tentative, not a definite red:
      // the same signature occurs when ASR garbles a correct reading.
      expect(tentative(events), contains(1));
      expect(seq.targetWordCursor, 4);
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
      final jumpedSilently =
          seq.targetWordCursor >= 16 && reds(events).isEmpty;
      expect(jumpedSilently, isFalse,
          reason: 'divergence into similar/later wording must flag reds '
              'or refuse the jump');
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
