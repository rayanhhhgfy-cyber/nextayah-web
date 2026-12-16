import 'package:flutter_test/flutter_test.dart';
import 'package:recite_quran/recite_quran.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('indexes a real An-Naba recitation transcript conservatively', () async {
    // Produced by the bundled Zipformer ASR from EveryAyah's Husary 078001.mp3;
    // this tests phonetic search, not microphone capture or full navigation.
    const transcript = 'عَممممَيَتَسَااااءَلُۥۥۥۥن';
    final search = VoiceSearchController(engine: SherpaEngine());
    final result = await search.searchCandidates(transcript);
    expect(result, isNotNull);
    final candidates = result!.candidates;
    expect(result.isUnique, isFalse,
        reason: 'This short phrase has multiple candidates and must not trigger a confident jump.');
    expect(candidates.any((item) => item.surah == 78 && item.ayah == 1), isTrue,
        reason: 'The source audio is Surah An-Naba, Ayah 1');
    // No assertion of uniqueness: repeated Quranic phrases can be ambiguous.
  });
}
