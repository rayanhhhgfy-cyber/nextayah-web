import 'package:flutter_test/flutter_test.dart';
import 'package:the_great_quran/core/hifz_peek.dart';

void main() {
  group('classifyMistake (confirmed mistakes only)', () {
    test('red status counts as red', () {
      expect(classifyMistake(3, isHaraka: false), MistakeKind.red);
    });
    test('tajweed status counts as purple', () {
      expect(classifyMistake(2, isHaraka: false), MistakeKind.purple);
    });
    test('harakat uncertain counts as purple', () {
      expect(classifyMistake(5, isHaraka: true), MistakeKind.purple);
    });
    test('amber/uncertain, green, neutral, unread never count', () {
      expect(classifyMistake(5, isHaraka: false), isNull);
      expect(classifyMistake(1, isHaraka: false), isNull);
      expect(classifyMistake(4, isHaraka: false), isNull);
      expect(classifyMistake(null, isHaraka: false), isNull);
    });
  });

  group('HifzPeek reveal', () {
    tearDown(() => HifzPeek.instance.clear());

    test('word reveal matches only that word', () {
      HifzPeek.instance.peekWord(2, 5, 3);
      expect(HifzPeek.instance.isRevealed(2, 5, 3), isTrue);
      expect(HifzPeek.instance.isRevealed(2, 5, 4), isFalse);
      expect(HifzPeek.instance.isRevealed(2, 6, 3), isFalse);
    });

    test('ayah reveal matches every word of that ayah only', () {
      HifzPeek.instance.peekAyah(2, 5);
      expect(HifzPeek.instance.isRevealed(2, 5, 0), isTrue);
      expect(HifzPeek.instance.isRevealed(2, 5, 99), isTrue);
      expect(HifzPeek.instance.isRevealed(2, 6, 0), isFalse);
    });

    test('auto re-hides after the duration', () async {
      HifzPeek.instance
          .peekWord(1, 1, 0, duration: const Duration(milliseconds: 30));
      expect(HifzPeek.instance.isActive, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(HifzPeek.instance.isActive, isFalse);
    });

    test('clear hides immediately', () {
      HifzPeek.instance.peekAyah(1, 1);
      HifzPeek.instance.clear();
      expect(HifzPeek.instance.isRevealed(1, 1, 0), isFalse);
    });
  });
}
