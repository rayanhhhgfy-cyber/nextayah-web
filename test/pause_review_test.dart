import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/tracking/word/dictation_sequencer.dart';
import 'package:recite_quran/tracking/word/phoneme_alignment_isolate_protocol.dart';
import 'package:the_great_quran/core/speech_pause_detector.dart';
import 'package:the_great_quran/core/recitation_history.dart';

void main() {
  test('silence alone and short sounds do not trigger a pause', () {
    final detector = SpeechPauseDetector();
    expect(detector.add(Float32List(32000)), isFalse);
    expect(detector.add(Float32List.fromList(List.filled(1000, .1))), isFalse);
    expect(detector.add(Float32List(32000)), isFalse);
  });

  test('sustained sound then silence triggers once and rearms', () {
    final detector = SpeechPauseDetector();
    expect(detector.add(Float32List.fromList(List.filled(8000, .1))), isFalse);
    expect(detector.add(Float32List(24000)), isTrue);
    expect(detector.add(Float32List(24000)), isFalse);
    expect(detector.add(Float32List.fromList(List.filled(8000, .1))), isFalse);
    expect(detector.add(Float32List(24000)), isTrue);
  });

  test('unmatched speech at pause emits tentative event without advancing', () {
    final events = <Map<String, dynamic>>[];
    final seq = DictationSequencer(events.add);
    seq.setSurahReference(const SetSurahReferenceCommand(
      fullPhonemes: 'بسمالله', boundaries: [0, 3, 7],
      surahNumber: 1, forceClear: true,
    ));
    seq.reviewPause();
    expect(events.where((e) => e['is_uncertain'] == true), isEmpty);
    seq.syncStream(const SyncStreamCommand(asrText: 'طططط', timestamps: [], isNewSegment: true));
    final cursor = seq.targetWordCursor;
    seq.reviewPause();
    final flags = events.where((e) => e['is_uncertain'] == true).toList();
    expect(flags, hasLength(1));
    expect(flags.single['surah_number'], 1);
    expect(flags.single['word_id'], cursor);
    expect(flags.single['is_red'], isFalse);
    expect(seq.targetWordCursor, cursor);
    // A recognizer revision can still match; review did not lock the cursor.
    seq.syncStream(const SyncStreamCommand(asrText: 'بسم', timestamps: [], isNewSegment: true));
    expect(seq.targetWordCursor, greaterThan(cursor));
    expect(events.where((e) => e['event'] == 'highlight' && e['is_uncertain'] != true), isNotEmpty);
  });
  test('pause hint and command survive serialization without becoming errors', () {
    final command = IsolateCommand.fromMap(const ReviewPauseCommand().toMap());
    expect(command, isA<ReviewPauseCommand>());
    final event = IsolateEvent.fromMap(const WordMatchedEvent(
      wordId: 4, surahNumber: 1, cleanAsr: '', isUncertain: true,
    ).toMap()) as WordMatchedEvent;
    expect(event.isUncertain, isTrue);
    expect(event.isRed, isFalse);
    final marker = ReviewMarker.fromJson(const ReviewMarker(
      surah: 1, ayah: 1, wordIndex: 1, status: 5,
    ).toJson());
    expect(marker?.status, 5);
  });

  test('exact previous word can suppress pause hint without consuming speech', () {
    final events = <Map<String, dynamic>>[];
    final seq = DictationSequencer(events.add);
    seq.setSurahReference(const SetSurahReferenceCommand(
      fullPhonemes: 'الرحمنمالك', boundaries: [0, 6, 10],
      surahNumber: 1, forceClear: true,
    ));
    // Simulate the stream state after the first word was committed. Directly
    // set it so the test isolates pause review, not the fuzzy matcher.
    seq.targetWordCursor = 1;
    seq.currentSegmentAsrText = 'الرحمن';
    seq.asrCharAnchor = 0;
    seq.reviewPause();
    expect(events.where((e) => e['is_uncertain'] == true), isEmpty);
    expect(seq.targetWordCursor, 1);
    expect(seq.asrCharAnchor, 0);

    seq.currentSegmentAsrText = 'الرحم'; // partial replay of previous word
    seq.reviewPause();
    // Still resembles speech already read, not a wrong attempt at the
    // current word: flagging مالك yellow would be a false wrong.
    expect(events.where((e) => e['is_uncertain'] == true), isEmpty);
  });

  test('identical adjacent words: exact current word is not flagged', () {
    final events = <Map<String, dynamic>>[];
    final seq = DictationSequencer(events.add);
    seq.setSurahReference(const SetSurahReferenceCommand(
      fullPhonemes: 'الرحمنالرحمن', boundaries: [0, 6, 12],
      surahNumber: 1, forceClear: true,
    ));
    seq.targetWordCursor = 1;
    seq.currentSegmentAsrText = 'الرحمن';
    seq.reviewPause();
    expect(events.where((e) => e['is_uncertain'] == true), isEmpty);
    expect(seq.targetWordCursor, 1);
  });

}
