import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:the_great_quran/core/app_state.dart';
import 'package:the_great_quran/ui/widgets/dialogs/settings_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('existing install: all options toggles switch on once, position kept',
      () async {
    SharedPreferences.setMockInitialValues({
      'experimental_live_surah_follow': false,
      'experimental_pause_review': false,
      'correction_sound': false,
      'last_surah': 55,
      'last_ayah': 13,
      'last_mushaf_page': 531,
      'fontSize': 32.0,
    });
    final app = AppState.instance;
    await app.load();
    expect(app.liveSurahFollowNotifier.value, isTrue);
    expect(app.pauseReviewNotifier.value, isTrue);
    expect(app.correctionSoundNotifier.value, isTrue);
    expect(app.lastSurah, 55, reason: 'non-toggle prefs preserved');
    expect(app.lastAyah, 13);
    expect(app.currentMushafPage.value, 531);
    expect(app.fontSize, 32.0);

    // User turns one off afterwards: migration must not re-run.
    await app.setCorrectionSound(false);
    await app.load();
    expect(app.correctionSoundNotifier.value, isFalse,
        reason: 'one-time migration respects later user choice');
    expect(app.pauseReviewNotifier.value, isTrue);
  });

  testWidgets('settings sheet: toggles on, no telegram credit, Rayyan credit kept',
      (tester) async {
    SharedPreferences.setMockInitialValues({'lang': 'ar'});
    await AppState.instance.load();
    // AppState caches its prefs instance across tests in one process;
    // the migration test above already proves the defaults, here we
    // only verify the sheet renders them on with no telegram credit.
    await AppState.instance.setLiveSurahFollow(true);
    await AppState.instance.setPauseReview(true);
    await AppState.instance.setCorrectionSound(true);
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
        MaterialApp(home: MediaQuery(data: const MediaQueryData(textScaler: TextScaler.linear(0.7)), child: const Scaffold(body: SettingsSheet()))));
    await tester.pump();
    final switches = tester.widgetList<Switch>(find.byType(Switch)).toList();
    expect(switches.length, 3);
    expect(switches.every((s) => s.value), isTrue,
        reason: 'every options toggle on by default');
    expect(find.byIcon(Icons.telegram), findsNothing);
    expect(find.textContaining('AlQuranElMageed'), findsNothing);
    expect(find.text('Made by Rayyan Aljamal'), findsOneWidget);
  });
}
