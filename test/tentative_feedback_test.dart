import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:recite_quran/recite_quran.dart';
import 'package:the_great_quran/core/app_state.dart';
import 'package:the_great_quran/ui/widgets/dialogs/app_guide_dialogs.dart';
import 'package:the_great_quran/ui/widgets/dialogs/error_detail_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    if (AppState.instance.isArabic) AppState.instance.toggleLanguage();
  });

  testWidgets('guide describes highlights as estimates', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AppGuideDialog())));
    await tester.pump();
    expect(find.text('Green: possible match'), findsOneWidget);
    expect(find.text('Warning: review suggested'), findsOneWidget);
    expect(find.text('Red: Error'), findsNothing);
    expect(find.textContaining('Recognition can be wrong'), findsOneWidget);
  });

  testWidgets('phonetic detail identifies model output as tentative', (tester) async {
    final reciterError = ReciterError(
      errorType: ErrorCategory.normal, speechErrorType: SpeechErrorType.replace,
      expectedPh: 'ب', predictedPh: 'ت',
    );
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ErrorDetailDialog(
      word: 'بسم', errors: [reciterError],
    ))));
    await tester.pump();
    expect(find.textContaining('tentative recognition suggestions'), findsOneWidget);
    expect(find.text('Possible pronunciation difference'), findsOneWidget);
    expect(find.text('Recognized'), findsOneWidget);
    expect(find.text('Reference'), findsOneWidget);
    expect(find.text('Yours'), findsNothing);
  });
}
