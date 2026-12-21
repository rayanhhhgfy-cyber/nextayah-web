// Lag / cursor-stall regression: Al-Baqarah 183-184 (long, madd-heavy
// ayahs) in the full surah-2 reference, streamed like live ASR.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';

({List<String> words, List<int> ayahStarts, int start183}) loadBaqarah() {
  final data = jsonDecode(File(
          'packages/recite_quran/assets/model/ordered_quran_phonemes.json')
      .readAsStringSync()) as Map<String, dynamic>;
  final verses = data['verses'] as Map<String, dynamic>;
  final keys = verses.keys
      .where((k) => k.startsWith('2:'))
      .toList()
    ..sort((a, b) =>
        int.parse(a.split(':')[1]).compareTo(int.parse(b.split(':')[1])));
  final words = <String>[];
  final ayahStarts = <int>[];
  var start183 = 0;
  for (final k in keys) {
    if (k == '2:183') start183 = words.length;
    ayahStarts.add(words.length);
    words.addAll(((verses[k] as Map)['aya_phonemes_list'] as List)
        .map((w) => w as String));
  }
  return (words: words, ayahStarts: ayahStarts, start183: start183);
}

class Run {
  final events = <Map<String, dynamic>>[];
  late final DictationSequencer seq;
  Run(List<String> words, List<int> ayahStarts, int startWord) {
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
      surahNumber: 2,
      forceClear: true,
      startGlobalWord: startWord,
      ayahStartWords: ayahStarts,
    ));
  }
  int feed(String text) {
    final sw = Stopwatch()..start();
    seq.syncStream(SyncStreamCommand(
        asrText: text,
        timestamps: List.filled(text.length, 0.0),
        isNewSegment: false));
    return sw.elapsedMicroseconds;
  }
}

void main() {
  final b = loadBaqarah();
  final passage = b.words.sublist(b.start183, b.start183 + 46); // 183+184
  final passageText = passage.join('');

  test('LAG exact stream 2:183-184 cursor keeps up', () {
    final run = Run(b.words, b.ayahStarts, b.start183);
    var maxUs = 0, totalUs = 0, syncs = 0;
    final lagByWord = <int>[];
    var fed = 0;
    for (var i = 4; i <= passageText.length; i += 4) {
      final us = run.feed(passageText.substring(0, i));
      maxUs = max(maxUs, us);
      totalUs += us;
      syncs++;
      // words fully fed so far
      var acc = 0, fedWords = 0;
      for (final w in passage) {
        acc += w.length;
        if (acc <= i) fedWords++;
      }
      lagByWord.add(fedWords - (run.seq.targetWordCursor - b.start183));
      fed = i;
    }
    run.feed(passageText);
    run.seq.flushPending();
    // ignore: avoid_print
    print('LAG exact: syncs=$syncs fed=$fed cursor=${run.seq.targetWordCursor} '
        'expected=${b.start183 + 46} maxSyncMs=${(maxUs / 1000).toStringAsFixed(2)} '
        'avgSyncMs=${(totalUs / syncs / 1000).toStringAsFixed(3)} '
        'maxLagWords=${lagByWord.reduce(max)} events=${run.events.length}');
    expect(run.seq.targetWordCursor, b.start183 + 46);
    expect(lagByWord.reduce(max), lessThanOrEqualTo(3),
        reason: 'cursor must stay within 3 words of speech fed');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('LAG stalled/garbled stream: per-sync cost stays bounded', () {
    final run = Run(b.words, b.ayahStarts, b.start183);
    // Reader reads on but ASR garbles badly (worst case stall): feed
    // passage with heavy substitutions, then keep feeding following
    // ayahs correctly. Cursor must recover and per-sync cost must not
    // blow up with the unconsumed buffer.
    final rng = Random(7);
    const cons = 'بتثجحخدذرزسشصضطظعغفقكلمنه';
    String garble(String t, double p) => t.split('').map((ch) {
          if (cons.contains(ch) && rng.nextDouble() < p) {
            return cons[rng.nextInt(cons.length)];
          }
          return ch;
        }).join('');
    final following =
        b.words.sublist(b.start183 + 46, b.start183 + 46 + 60).join('');
    final stream = garble(passageText, 0.45) + following;
    var maxUs = 0, totalUs = 0, syncs = 0;
    final cursorTrace = <int>[];
    for (var i = 4; i <= stream.length; i += 4) {
      final us = run.feed(stream.substring(0, i));
      maxUs = max(maxUs, us);
      totalUs += us;
      syncs++;
      if (i % 80 == 0) cursorTrace.add(run.seq.targetWordCursor);
    }
    run.feed(stream);
    run.seq.flushPending();
    // ignore: avoid_print
    print('LAG garbled: syncs=$syncs cursor=${run.seq.targetWordCursor} '
        'start=${b.start183} maxSyncMs=${(maxUs / 1000).toStringAsFixed(2)} '
        'avgSyncMs=${(totalUs / syncs / 1000).toStringAsFixed(3)} '
        'cursorTrace=$cursorTrace events=${run.events.length}');
    expect(run.seq.targetWordCursor, greaterThan(b.start183 + 46),
        reason: 'cursor must recover past the garbled ayahs, not stall');
    expect(maxUs / 1000, lessThan(50),
        reason: 'one sync must not block the main thread >50ms');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('LAG long stall buffer cost', () {
    final run = Run(b.words, b.ayahStarts, b.start183);
    // Pure garble for a long stretch (reader far ahead, ASR lost).
    var text = '';
    var maxUs = 0;
    for (var i = 0; i < 60; i++) {
      text += 'خخخخخخخخخخ';
      final us = run.feed(text);
      if (us > maxUs) maxUs = us;
    }
    // ignore: avoid_print
    print('LAG long-stall: buffer=${text.length} cursor=${run.seq.targetWordCursor} '
        'maxSyncMs=${(maxUs / 1000).toStringAsFixed(2)} events=${run.events.length}');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
