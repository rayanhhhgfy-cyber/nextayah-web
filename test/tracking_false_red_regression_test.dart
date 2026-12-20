// v32 false-red regressions. Rules under test:
// - red only when definitely wrong, with per-word heard evidence;
// - yellow = unsure / not heard well (omission, ASR drop, lag, garble);
// - purple harakat needs 2+ wrong vowels; one letter = red letter on amber;
// - no red without evidence, and heard text is never fabricated.
import 'package:flutter_test/flutter_test.dart';
import 'package:the_great_quran/core/highlighting_controller.dart';

const words = [
  'الرحمن', 'الرحيم', 'الحمد', 'لله', 'رب', 'العالمين', 'مالك', 'يوم',
  'الدين', 'اياك', 'نعبد', 'واياك', 'نستعين', 'اهدنا', 'الصراط', 'المستقيم',
];

DictationSequencer makeSeq(List<Map<String, dynamic>> events,
    {List<String> ws = words,
    int stall = 18,
    List<int> ayahStarts = const [],
    bool autoReanchor = true}) {
  final bounds = <int>[0];
  var c = 0;
  for (final w in ws) {
    c += w.length;
    bounds.add(c);
  }
  final seq = DictationSequencer(events.add);
  seq.updateConfig(TrackerConfig(
      enableAutoReanchor: autoReanchor, reanchorStallThreshold: stall));
  seq.setSurahReference(SetSurahReferenceCommand(
    fullPhonemes: ws.join(''),
    boundaries: bounds,
    surahNumber: 1,
    forceClear: true,
    ayahStartWords: ayahStarts,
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

List<Map<String, dynamic>> highlights(List<Map<String, dynamic>> e) =>
    e.where((m) => m['event'] == 'highlight').toList();
Set<int> reds(List<Map<String, dynamic>> e) => highlights(e)
    .where((m) => m['is_red'] == true)
    .map((m) => m['word_id'] as int)
    .toSet();
Set<int> tentative(List<Map<String, dynamic>> e) => highlights(e)
    .where((m) => m['is_uncertain'] == true)
    .map((m) => m['word_id'] as int)
    .toSet();
Map<String, dynamic> eventFor(List<Map<String, dynamic>> e, int word) =>
    highlights(e).lastWhere((m) => m['word_id'] == word);

void main() {
  group('verdict tier', () {
    test('madd deletion is not a hard error', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // العالمين heard without its madd alif (العلمين), then مالك correct.
      feed(seq, words.sublist(0, 5).join('') + 'العلمين' + words[6]);
      expect(reds(events), isEmpty);
      expect(tentative(events), isNot(contains(5)),
          reason: 'a dropped madd on correct reading must not flag');
      expect(seq.targetWordCursor, 7);
    });

    test('two hard errors not dominating a long word stay amber', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 15).join('') + 'المستخيخ');
      seq.flushPending();
      expect(reds(events), isNot(contains(15)));
      final ev = eventFor(events, 15);
      expect(ev['is_uncertain'], isTrue);
      expect(ev['error_letters'], isNotEmpty,
          reason: 'error letters render red on the amber word');
    });

    test('one wrong letter is amber with that letter, never whole red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 15).join('') + 'المستقيخ');
      seq.flushPending();
      expect(reds(events), isEmpty);
      final ev = eventFor(events, 15);
      expect(ev['is_uncertain'], isTrue);
      expect(ev['error_letters'], contains(7));
    });

    test('two wrong harakat flag haraka amber, one stays green', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, ws: const ['بَسَمَ', 'الرحمن', 'الرحيم']);
      feed(seq, 'بُسُمَ' + 'الرحمن' + 'الرحيم');
      expect(reds(events), isEmpty);
      final ev = eventFor(events, 0);
      expect(ev['is_uncertain'], isTrue);
      expect(ev['is_haraka'], isTrue,
          reason: 'harakat mistakes render purple, not yellow/red');

      final events2 = <Map<String, dynamic>>[];
      final seq2 = makeSeq(events2, ws: const ['بَسَمَ', 'الرحمن', 'الرحيم']);
      feed(seq2, 'بُسَمَ' + 'الرحمن' + 'الرحيم');
      expect(tentative(events2), isNot(contains(0)),
          reason: 'a single wrong harakah is within ASR vowel noise');
    });
  });

  group('whole-word substitution strictness', () {
    test('half-similar garble is amber, not red (similarity > 0.34)', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // الرحيم heard as خخحيم: skeleton shares حيم = 3/6 = 0.50.
      feed(seq, words[0] + 'خخحيم' + words[2] + words[3]);
      expect(reds(events), isNot(contains(1)));
      expect(tentative(events), contains(1));
      expect(eventFor(events, 1)['clean_asr'], 'خخحيم',
          reason: 'heard evidence is the actual speech');
    });

    test('short reference word never whole-word reds', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // لله (skeleton 3) replaced by garbage, then رب العالمين correct.
      feed(seq, words.sublist(0, 3).join('') + 'خخخخ' + words[4] + words[5]);
      expect(reds(events), isNot(contains(3)),
          reason: 'skeleton < 4 is too little evidence for definite red');
      expect(tentative(events), contains(3));
    });

    test('true whole-word substitution still reds with heard evidence', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + 'زززززز' + words[2] + words[3]);
      expect(reds(events), contains(1));
      final ev = eventFor(events, 1);
      expect(ev['clean_asr'], 'زززززز');
      expect(ev['expected_phonemes'], words[1]);
    });
  });

  group('skipped words need per-word evidence', () {
    test('omitted words are yellow with empty heard, never fabricated', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words[0] + words[4] + words[5]);
      expect(reds(events), isEmpty);
      expect(tentative(events), containsAll([1, 2, 3]));
      for (final w in [1, 2, 3]) {
        final ev = eventFor(events, w);
        expect(ev['clean_asr'], '',
            reason: 'heard must not be fabricated from the next word');
        expect(ev['expected_phonemes'], words[w]);
      }
    });

    test('only the first skipped word can red on the leading speech', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // Whole wrong word for الرحيم, الحمد also skipped, then لله رب.
      feed(seq, words[0] + 'زززززز' + words[3] + words[4]);
      expect(reds(events), contains(1));
      expect(reds(events), isNot(contains(2)),
          reason: 'the same speech cannot evidence two reds');
      expect(tentative(events), contains(2));
      expect(eventFor(events, 2)['clean_asr'], '');
    });
  });

  group('reanchor and flush', () {
    test('forward reanchor jump flags jumped words yellow, not red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(10).join(''));
      seq.flushPending();
      expect(reds(events), isEmpty,
          reason: 'jumped-over words have no per-word evidence');
      expect(tentative(events), containsAll([0, 5, 9]));
      for (final w in [0, 5, 9]) {
        expect(eventFor(events, w)['clean_asr'], '');
      }
      expect(seq.targetWordCursor, words.length);
    });

    test('flush of a lagging partial caps at amber, not red', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      // مالك heard only as ماخ when recitation stops (tail not emitted).
      feed(seq, words.sublist(0, 6).join('') + 'ماخ');
      seq.flushPending();
      expect(reds(events), isNot(contains(6)));
      expect(tentative(events), contains(6));
    });

    test('flush of a strict substitution still reds', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, words.sublist(0, 6).join('') + 'خخخخ');
      seq.flushPending();
      expect(reds(events), contains(6));
      expect(eventFor(events, 6)['clean_asr'], 'خخخخ');
    });
  });

  group('pause hint', () {
    test('lagging partial of the current word is not flagged', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, 'الرح');
      seq.reviewPause();
      expect(
          highlights(events).where((m) => m['is_uncertain'] == true), isEmpty,
          reason: 'a correct partial at a pause is not a mistake');
    });

    test('wrong speech at a pause is a tagged pause hint, not a verdict',
        () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events);
      feed(seq, 'طططططط');
      seq.reviewPause();
      final flags =
          highlights(events).where((m) => m['is_uncertain'] == true).toList();
      expect(flags, hasLength(1));
      expect(flags.single['is_pause_hint'], isTrue,
          reason: 'UI clears pause amber once recitation passes it');
      expect(flags.single['is_red'], isFalse);
      expect(seq.targetWordCursor, 0);
    });

    test('pause hint survives protocol serialization', () {
      final event = IsolateEvent.fromMap(const WordMatchedEvent(
        wordId: 2,
        surahNumber: 1,
        cleanAsr: 'طط',
        isUncertain: true,
        isPauseHint: true,
      ).toMap()) as WordMatchedEvent;
      expect(event.isPauseHint, isTrue);
      expect(event.isUncertain, isTrue);
    });
  });

  group('highlight store downgrade', () {
    test('stored verdict can be downgraded and cleared on reread', () {
      final store = HighlightStore();
      store.markRed(1, 1, 0);
      expect(store.getWordStatus(1, 1, 0), 3);
      store.markGreen(1, 1, 0);
      expect(store.getWordStatus(1, 1, 0), 1,
          reason: 'reread correct must clear the red');
      store.markRed(1, 1, 1);
      store.markNeutral(1, 1, 1);
      expect(store.getWordStatus(1, 1, 1), 4);
      store.markYellow(1, 1, 2);
      store.clearWord(1, 1, 2);
      expect(store.getWordStatus(1, 1, 2), 0,
          reason: 'tentative revision replaces the stored verdict');
      expect(store.hasAyahHighlights(1, 1), isTrue);
      store.clearWord(1, 1, 0);
      store.clearWord(1, 1, 1);
      expect(store.hasAyahHighlights(1, 1), isFalse);
    });
  });

  group('reread same ayah', () {
    // Ayah 1 = words 0-3, ayah 2 = words 4-7.
    const ayahStarts = [0, 4];

    /// Final verdict per word after applying every event in order,
    /// mirroring what the UI store (and mistake counter) would hold.
    Map<int, String> finalState(List<Map<String, dynamic>> e) {
      final state = <int, String>{};
      for (final m in highlights(e)) {
        final w = m['word_id'] as int;
        if (m['is_neutral'] == true) {
          state[w] = 'neutral';
        } else if (m['is_red'] == true) {
          state[w] = 'red';
        } else if (m['is_uncertain'] == true) {
          state[w] = 'uncertain';
        } else {
          state[w] = 'green';
        }
      }
      return state;
    }

    test('repeating ayah to correct resets verdicts, no double count', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, ayahStarts: ayahStarts);
      // First pass: word 1 whole-word wrong, rest of ayah 1 + رب read.
      final firstPass = words[0] + 'زززززز' + words[2] + words[3] + words[4];
      feed(seq, firstPass);
      expect(reds(events), contains(1));
      expect(seq.targetWordCursor, 5);
      // He repeats ayah 1 correctly, then continues into ayah 2.
      feed(seq,
          firstPass + words.sublist(0, 4).join('') + words[4] + words[5]);
      final neutrals = highlights(events)
          .where((m) => m['is_neutral'] == true)
          .map((m) => m['word_id'] as int)
          .toSet();
      expect(neutrals, containsAll([0, 1, 2, 3]),
          reason: 'whole ayah verdicts reset on restart');
      final state = finalState(events);
      expect(state[1], 'green',
          reason: 'corrected word must not stay red or double count');
      expect(state.values.where((v) => v == 'red'), isEmpty);
      expect(seq.committedRedWords, isEmpty);
      expect(seq.targetWordCursor, 6);
    });

    test('garbled ayah restart still detected at ayah start', () {
      final events = <Map<String, dynamic>>[];
      const ws = ['المستقيم', 'الرحمن', 'الرحيم', 'الحمد', 'لله', 'رب'];
      final seq = makeSeq(events, ws: ws, ayahStarts: const [0, 4]);
      final firstPass = ws.sublist(0, 5).join('');
      feed(seq, firstPass);
      expect(seq.targetWordCursor, 5);
      // Repeat ayah 1 with the first word garbled (2 wrong letters,
      // cost 0.25: beyond the strict mid-ayah reread threshold).
      feed(seq, firstPass + 'المستخيخ' + ws[1] + ws[2] + ws[3]);
      final neutrals = highlights(events)
          .where((m) => m['is_neutral'] == true)
          .map((m) => m['word_id'] as int)
          .toSet();
      expect(neutrals, containsAll([0, 1, 2, 3]),
          reason: 'ayah restart detected despite garbled first word');
      expect(seq.targetWordCursor, 4);
      expect(reds(events), isEmpty);
    });

    test('ayah starts survive protocol serialization', () {
      final cmd = IsolateCommand.fromMap(const SetSurahReferenceCommand(
        fullPhonemes: 'بسم',
        boundaries: [0, 3],
        surahNumber: 1,
        ayahStartWords: [0, 4, 9],
      ).toMap()) as SetSurahReferenceCommand;
      expect(cmd.ayahStartWords, [0, 4, 9]);
    });
  });

  group('cursor watchdog', () {
    test('long garble then far correct word: cursor jumps, not stuck', () {
      final events = <Map<String, dynamic>>[];
      // Auto-reanchor off: the watchdog alone must guarantee progress.
      final seq = makeSeq(events, autoReanchor: false);
      feed(seq, 'خ' * 24 + words.sublist(10).join(''));
      seq.flushPending();
      expect(seq.targetWordCursor, words.length,
          reason: 'cursor must reach the matched words, never stay stuck');
      expect(reds(events), isEmpty);
      expect(tentative(events), contains(0));
    });

    test('pure garble: forced advance, yellow not red, keeps moving', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, autoReanchor: false);
      feed(seq, 'خ' * 80);
      final afterFirst = seq.targetWordCursor;
      expect(afterFirst, greaterThan(0),
          reason: 'tokens advanced with no match: cursor must move');
      expect(reds(events), isEmpty,
          reason: 'forced advance is yellow unsure, never red');
      expect(tentative(events), contains(0));
      // More tokens: cursor keeps advancing, never parks forever.
      feed(seq, 'خ' * 160);
      expect(seq.targetWordCursor, greaterThan(afterFirst));
      expect(seq.targetWordCursor, lessThanOrEqualTo(words.length));
    });

    test('normal correct recitation never triggers watchdog', () {
      final events = <Map<String, dynamic>>[];
      final seq = makeSeq(events, autoReanchor: false);
      feed(seq, words.join(''));
      expect(seq.targetWordCursor, words.length);
      expect(reds(events), isEmpty);
      expect(tentative(events), isEmpty);
    });
  });
}
