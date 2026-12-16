import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

void main() {
  test('alignment event carries its source Surah across the message boundary', () {
    const event = WordMatchedEvent(wordId: 3, surahNumber: 78, cleanAsr: 'ن');
    final decoded = IsolateEvent.fromMap(event.toMap()) as WordMatchedEvent;
    expect(decoded.surahNumber, 78);
    expect(decoded.wordId, 3);
  });

  test('old messages without a Surah remain compatible', () {
    final decoded = IsolateEvent.fromMap({
      'event': 'highlight', 'word_id': 0, 'clean_asr': '',
    }) as WordMatchedEvent;
    expect(decoded.surahNumber, 0);
  });
}
