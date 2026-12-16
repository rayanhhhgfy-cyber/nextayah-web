import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:the_great_quran/core/recitation_history.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  RecitationSession session(int i) => RecitationSession(
        startedAt: DateTime.utc(2025, 1, 1).add(Duration(minutes: i)),
        endedAt:
            DateTime.utc(2025, 1, 1).add(Duration(minutes: i, seconds: 30)),
        startSurah: 1,
        startAyah: 1,
      );

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('persists newest first and clears', () async {
    await Future.wait([
      RecitationHistory.instance.add(session(0)),
      RecitationHistory.instance.add(session(1))
    ]);
    final saved = await RecitationHistory.instance.load();
    expect(saved, hasLength(2));
    expect(saved.first.startedAt, session(1).startedAt);
    expect(saved.first.duration.inSeconds, 30);
    await RecitationHistory.instance.clear();
    expect(await RecitationHistory.instance.load(), isEmpty);
  });

  test('bounds retained sessions', () async {
    for (var i = 0; i < 102; i++) {
      await RecitationHistory.instance.add(session(i));
    }
    expect(await RecitationHistory.instance.load(), hasLength(100));
  });

  test('ignores malformed entries and corrupt data', () async {
    SharedPreferences.setMockInitialValues({
      'recitation_sessions_v1': jsonEncode([
        {'startSurah': 1},
        session(0).toJson()
      ])
    });
    expect(await RecitationHistory.instance.load(), hasLength(1));
    SharedPreferences.setMockInitialValues(
        {'recitation_sessions_v1': '{broken'});
    expect(await RecitationHistory.instance.load(), isEmpty);
  });
  test('round trips tentative observations without audio or transcript', () async {
    final entry = RecitationSession(
      startedAt: DateTime.utc(2025), endedAt: DateTime.utc(2025, 1, 1, 0, 1),
      startSurah: 1, startAyah: 1, observedWords: 3,
      reviewMarkers: const [ReviewMarker(surah: 1, ayah: 1, wordIndex: 2, status: 2)],
      reviewMarkersTruncated: true,
    );
    await RecitationHistory.instance.add(entry);
    final saved = (await RecitationHistory.instance.load()).single;
    expect(saved.observedWords, 3);
    expect(saved.reviewMarkers.single.wordIndex, 2);
    expect(saved.reviewMarkers.single.status, 2);
    expect(saved.reviewMarkersTruncated, isTrue);
    final prefs = await SharedPreferences.getInstance();
    final json = prefs.getString('recitation_sessions_v1')!;
    expect(json, isNot(contains('audio')));
    expect(json, isNot(contains('transcript')));
  });

  test('reads legacy entries and bounds malformed review markers', () {
    final legacy = session(0).toJson()..remove('reviewMarkers')..remove('reviewMarkersTruncated');
    expect(RecitationSession.fromJson(legacy)!.observedWords, isNull);
    legacy['reviewMarkers'] = [
      {'surah': 115, 'ayah': 1, 'wordIndex': 0, 'status': 2},
      ...List.generate(205, (_) => {'surah': 1, 'ayah': 1, 'wordIndex': 0, 'status': 3}),
    ];
    final parsed = RecitationSession.fromJson(legacy)!;
    expect(parsed.reviewMarkers, hasLength(199));
    expect(ReviewMarker.fromJson({'surah': 1, 'ayah': 1, 'wordIndex': -1, 'status': 3}), isNull);
  });

}
