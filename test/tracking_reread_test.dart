import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

// Synthetic phoneme words (distinct consonant skeletons, no spaces).
const words = ['بسم', 'الرحمن', 'الرحيم', 'الحمد', 'لله', 'رب', 'العالمين', 'مالك'];
final phonemes = words.join('');
final boundaries = <int>[0];
void _initBounds() {
  if (boundaries.length > 1) return;
  var c = 0;
  for (final w in words) {
    c += w.length;
    boundaries.add(c);
  }
}

DictationSequencer makeSeq(List<Map<String, dynamic>> events,
    {bool tajweed = false}) {
  _initBounds();
  final seq = DictationSequencer(events.add);
  seq.updateConfig(const TrackerConfig(enableAutoReanchor: true));
  seq.setSurahReference(SetSurahReferenceCommand(
    fullPhonemes: phonemes,
    boundaries: boundaries,
    surahNumber: 1,
    isTajweed: tajweed,
    forceClear: true,
  ));
  return seq;
}

void feed(DictationSequencer seq, String text, {bool newSegment = false}) {
  seq.syncStream(SyncStreamCommand(
    asrText: text,
    timestamps: List.filled(text.length, 0.0),
    isNewSegment: newSegment,
  ));
}

List<Map<String, dynamic>> highlights(List<Map<String, dynamic>> e) =>
    e.where((m) => m['event'] == 'highlight').toList();

void main() {
  test('rereading previous ayah rewinds and re-tracks', () {
    final events = <Map<String, dynamic>>[];
    final seq = makeSeq(events);
    final first = words.sublist(0, 4).join('');
    feed(seq, first);
    expect(seq.targetWordCursor, 4, reason: 'forward tracking works');
    // Reciter rereads from the start instead of continuing.
    feed(seq, first + words.sublist(0, 3).join(''));
    expect(seq.targetWordCursor, 3,
        reason: 'reread should rewind cursor to the repeated words');
    final neutrals =
        highlights(events).where((m) => m['is_neutral'] == true).toList();
    expect(neutrals, isNotEmpty,
        reason: 'rewound words must clear their old highlights');
  });

  test('reread works in tajweed mode too', () {
    final events = <Map<String, dynamic>>[];
    final seq = makeSeq(events, tajweed: true);
    final first = words.sublist(0, 4).join('');
    feed(seq, first);
    feed(seq, first + words.sublist(0, 2).join(''));
    expect(seq.targetWordCursor, 2);
  });

  test('mispronounced word then correct next word marks tentative flag', () {
    final events = <Map<String, dynamic>>[];
    final seq = makeSeq(events);
    // Word 0 correct, word 1 badly wrong, word 2 correct.
    feed(seq, words[0] + 'خخخخخ' + words[2]);
    final flags = highlights(events)
        .where((m) => m['is_red'] == true || m['is_uncertain'] == true)
        .map((m) => m['word_id'])
        .toList();
    expect(flags, contains(1), reason: 'wrong word should be flagged');
    expect(seq.committedGreenWords, contains(2));
  });

  test('normal forward recitation is unaffected', () {
    final events = <Map<String, dynamic>>[];
    final seq = makeSeq(events);
    feed(seq, words.join(''));
    expect(seq.targetWordCursor, words.length);
    expect(seq.committedRedWords, isEmpty);
  });

  test('single short common word does not false-rewind', () {
    final events = <Map<String, dynamic>>[];
    final seq = makeSeq(events);
    feed(seq, words.sublist(0, 5).join(''));
    expect(seq.targetWordCursor, 5);
    // Saying just "لله" (word 4) again with nothing after it is ambiguous;
    // cursor must not jump around on it alone.
    feed(seq, words.sublist(0, 5).join('') + words[4]);
    expect(seq.targetWordCursor, greaterThanOrEqualTo(5));
  });

  test('garbage before a word does not free-pass it green', () {
    final events = <Map<String, dynamic>>[];
    final seq = makeSeq(events);
    // Long garbage then word 0: free-start must not swallow unlimited noise.
    feed(seq, 'خخخخخخخخ' + words[0]);
    expect(seq.committedGreenWords.contains(0), isFalse,
        reason: 'unlimited free-start hides errors');
  });
}
