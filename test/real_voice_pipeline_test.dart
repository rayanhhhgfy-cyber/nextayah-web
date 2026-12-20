// Real-voice pipeline test (2026-12-20): audio -> sherpa zipformer
// phoneme ASR (same model as the app) -> DictationSequencer.
// Sources: sheikh = Alafasy 1:2 (islamic.network CDN); others =
// Piper ar_JO-kareem TTS reading deliberately wrong text.
// ASR outputs below are the verbatim model transcripts.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

List<String> surahWords(int surah) {
  final data = jsonDecode(File(
          'packages/recite_quran/assets/model/ordered_quran_phonemes.json')
      .readAsStringSync()) as Map<String, dynamic>;
  final verses = data['verses'] as Map<String, dynamic>;
  final words = <String>[];
  for (final e in verses.entries) {
    if (int.parse(e.key.split(':')[0]) == surah) {
      words.addAll(((e.value as Map)['aya_phonemes_list'] as List)
          .map((w) => w as String));
    }
  }
  return words;
}

List<Map<String, dynamic>> run(String asr, {int startWord = 0}) {
  final words = surahWords(1);
  final bounds = <int>[0];
  var c = 0;
  for (final w in words) { c += w.length; bounds.add(c); }
  final events = <Map<String, dynamic>>[];
  final seq = DictationSequencer(events.add);
  seq.updateConfig(const TrackerConfig(
      enableAutoReanchor: true, reanchorStallThreshold: 36));
  seq.setSurahReference(SetSurahReferenceCommand(
    fullPhonemes: words.join(''), boundaries: bounds,
    surahNumber: 1, forceClear: true, startGlobalWord: startWord));
  // Stream in chunks like live ASR partials.
  for (var i = 4; i <= asr.length; i += 4) {
    final part = asr.substring(0, i);
    seq.syncStream(SyncStreamCommand(
        asrText: part,
        timestamps: List.filled(part.length, 0.0),
        isNewSegment: false));
  }
  seq.syncStream(SyncStreamCommand(
      asrText: asr,
      timestamps: List.filled(asr.length, 0.0),
      isNewSegment: false));
  seq.flushPending();
  return events.where((m) => m['event'] == 'highlight').toList();
}

void main() {
  test('real sheikh + TTS correct: no red', () {
    for (final asr in [
      'ءَلحَمدُلِللَااهِرَببِلعَاالَمِۦۦۦۦن', // Alafasy 1:2
      'لحَمدُلِللَااهِرَببِلعَاالَمِۦۦن', // TTS correct
    ]) {
      final ev = run(asr, startWord: 4); // 1:2 starts at word 4
      // ignore: avoid_print
      print('correct: $ev');
      expect(ev.where((m) => m['is_red'] == true), isEmpty);
    }
  });
  test('real whole-word substitution: red with evidence', () {
    final ev = run('ءَلحَمدُلِللَااهِرَببُلجِننننِوَلءِنسِ', startWord: 4);
    // ignore: avoid_print
    print('whole_word: $ev');
    final reds = ev.where((m) => m['is_red'] == true).toList();
    expect(reds, isNotEmpty);
    for (final r in reds) {
      expect((r['expected_phonemes'] as String? ?? ''), isNotEmpty);
      expect((r['clean_asr'] as String? ?? ''), isNotEmpty);
    }
  });
  test('real letter/harakat TTS variants: ASR normalization limit', () {
    // اهدنا الصراط المستقيم is 1:6, starts after 1:1-5 words.
    final words = surahWords(1);
    // find start by feeding from surah start is complex; use offset
    // computed from ayah word counts in phoneme json order:
    final evLetter = run('ءَهدِنَااسسَرَااطَلمُستَقِۦۦم', startWord: 17);
    // ignore: avoid_print
    print('letter (words=${words.length}): $evLetter');
    final evHaraka = run('لحَمدُلِللَااهِرَببَلعَاالَمِۦۦن', startWord: 4);
    // ignore: avoid_print
    print('harakat: $evHaraka');
    // Known limit (real-voice finding): Piper TTS + the Quran-trained
    // ASR normalize ص->س and a single wrong harakah back to the
    // correct phonemes, so neither is flagged. Documented, not hidden.
    expect(evLetter.where((m) => m['is_red'] == true), isEmpty);
    expect(evHaraka.where((m) => m['is_red'] == true), isEmpty);
  });
}
