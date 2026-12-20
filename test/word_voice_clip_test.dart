import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:the_great_quran/core/word_voice_store.dart';

void main() {
  test('clip carries full 1s before and 1s after the word', () {
    final store = WordVoiceStore.instance..resetSession();
    // 6 seconds of audio; word at 3.0-3.5s.
    store.addChunk(Float32List(16000 * 6));
    final clip = store.cutClip(3.0, 3.5)!;
    final seconds = (clip.length - 44) / 2 / 16000;
    expect(seconds, closeTo(2.5, 0.01)); // 1 + 0.5 + 1
  });
  test('clip ends at stop when +1s was not recorded', () {
    final store = WordVoiceStore.instance..resetSession();
    store.addChunk(Float32List(16000 * 4)); // stopped at 4.0s
    final clip = store.cutClip(3.0, 3.5)!;
    final seconds = (clip.length - 44) / 2 / 16000;
    expect(seconds, closeTo(2.0, 0.01)); // 2.0 -> 4.0 (stop)
  });
}
