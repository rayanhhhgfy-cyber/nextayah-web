// lib/tracking/word/phoneme_alignment_isolate_protocol.dart
import '../../data/quran_data.dart';
import '../tracker_config.dart';

export '../tracker_config.dart';

// ═══════════════════════════════════════════════════════════════════════════════
// ISOLATE PROTOCOL (Commands: Main UI ➔ Isolate | Events: Isolate ➔ Main UI)
// ═══════════════════════════════════════════════════════════════════════════════

/// Sealed base class for all commands sent from Main UI Thread ➔ Alignment Worker.
sealed class IsolateCommand {
  const IsolateCommand();

  Map<String, dynamic> toMap();

  static IsolateCommand fromMap(Map map) {
    final command = map['command'] as String?;
    switch (command) {
      case 'set_surah_reference':
        final rawRules = map['wordRules'] as List?;
        final List<List<WordTajweedRule>>? wordRules = rawRules?.map((l) {
          return (l as List)
              .map((r) => WordTajweedRule.fromMap(r as Map))
              .toList();
        }).toList();

        return SetSurahReferenceCommand(
          fullPhonemes: map['phonemes'] as String,
          boundaries: (map['boundaries'] as List).cast<int>(),
          surahNumber: map['surahNumber'] as int? ?? 0,
          isTajweed: map['isTajweed'] as bool? ?? false,
          forceClear: map['forceClear'] as bool? ?? false,
          startGlobalWord: map['startGlobalWord'] as int? ?? 0,
          wordRules: wordRules,
          ayahStartWords: (map['ayahStartWords'] as List?)
                  ?.map((e) => (e as num).toInt())
                  .toList() ??
              const [],
        );

      case 'sync_stream':
        return SyncStreamCommand(
          asrText: map['text'] as String? ??
              (map['tokens'] as List?)?.join('') ??
              '',
          timestamps: (map['timestamps'] as List?)
                  ?.map((e) => (e as num?)?.toDouble() ?? 0.0)
                  .toList() ??
              const [],
          isNewSegment: map['is_new_segment'] as bool? ?? false,
          ayahNumber: map['ayah_number'] as int? ?? 0,
        );

      case 'review_pause':
        return const ReviewPauseCommand();

      case 'flush_pending':
        return const FlushPendingCommand();

      case 'jump_to_word':
        return JumpToWordCommand(
          globalWordIndex: map['global_word_index'] as int? ?? 0,
        );

      case 'set_tajweed_mode':
        return SetTajweedModeCommand(
          isTajweed: map['is_tajweed'] as bool? ?? false,
        );

      case 'update_config':
        return UpdateTrackerConfigCommand(
          config: TrackerConfig(
            recitationSpeed:
                RecitationSpeed.fromName(map['recitationSpeed'] as String?),
            matchingStrictness: MatchingStrictness.fromName(
                map['matchingStrictness'] as String?),
            enableEarlyMatching: map['enableEarlyMatching'] as bool? ?? true,
            enableAutoReanchor: map['enableAutoReanchor'] as bool? ?? false,
            reanchorStallThreshold: map['reanchorStallThreshold'] as int? ?? 24,
          ),
        );

      case 'stop':
        return const StopIsolateCommand();

      default:
        throw ArgumentError('Unknown IsolateCommand: $command');
    }
  }
}

class SetSurahReferenceCommand extends IsolateCommand {
  final String fullPhonemes;
  final List<int> boundaries;
  final int surahNumber;
  final bool isTajweed;
  final bool forceClear;
  final int startGlobalWord;
  final List<List<WordTajweedRule>>? wordRules;

  /// Global word indices where each ayah starts, for reread-restart
  /// detection: repeating an ayah to correct it rewinds to its start
  /// and resets that ayah's verdicts instead of double-counting them.
  final List<int> ayahStartWords;

  const SetSurahReferenceCommand({
    required this.fullPhonemes,
    required this.boundaries,
    required this.surahNumber,
    this.isTajweed = false,
    this.forceClear = false,
    this.startGlobalWord = 0,
    this.wordRules,
    this.ayahStartWords = const [],
  });

  @override
  Map<String, dynamic> toMap() => {
        'command': 'set_surah_reference',
        'phonemes': fullPhonemes,
        'boundaries': boundaries,
        'surahNumber': surahNumber,
        'isTajweed': isTajweed,
        'forceClear': forceClear,
        'startGlobalWord': startGlobalWord,
        'wordRules': wordRules
            ?.map((list) => list.map((r) => r.toMap()).toList())
            .toList(),
        'ayahStartWords': ayahStartWords,
      };
}

class SyncStreamCommand extends IsolateCommand {
  final String asrText;
  final List<double> timestamps;
  final bool isNewSegment;
  final int ayahNumber;

  const SyncStreamCommand({
    required this.asrText,
    required this.timestamps,
    this.isNewSegment = false,
    this.ayahNumber = 0,
  });

  @override
  Map<String, dynamic> toMap() => {
        'command': 'sync_stream',
        'text': asrText,
        'timestamps': timestamps,
        'is_new_segment': isNewSegment,
        'ayah_number': ayahNumber,
      };
}

/// Request a tentative review of unmatched speech at a detected pause.
class ReviewPauseCommand extends IsolateCommand {
  const ReviewPauseCommand();
  @override
  Map<String, dynamic> toMap() => {'command': 'review_pause'};
}

/// Finalize the pending frontier word verdict when recitation stops.
class FlushPendingCommand extends IsolateCommand {
  const FlushPendingCommand();
  @override
  Map<String, dynamic> toMap() => {'command': 'flush_pending'};
}

class JumpToWordCommand extends IsolateCommand {
  final int globalWordIndex;
  const JumpToWordCommand({required this.globalWordIndex});

  @override
  Map<String, dynamic> toMap() => {
        'command': 'jump_to_word',
        'global_word_index': globalWordIndex,
      };
}

class SetTajweedModeCommand extends IsolateCommand {
  final bool isTajweed;
  const SetTajweedModeCommand({required this.isTajweed});

  @override
  Map<String, dynamic> toMap() => {
        'command': 'set_tajweed_mode',
        'is_tajweed': isTajweed,
      };
}

class UpdateTrackerConfigCommand extends IsolateCommand {
  final TrackerConfig config;
  const UpdateTrackerConfigCommand({required this.config});

  @override
  Map<String, dynamic> toMap() => {
        'command': 'update_config',
        'recitationSpeed': config.recitationSpeed.name,
        'matchingStrictness': config.matchingStrictness.name,
        'enableEarlyMatching': config.enableEarlyMatching,
        'enableAutoReanchor': config.enableAutoReanchor,
        'reanchorStallThreshold': config.reanchorStallThreshold,
      };
}

class StopIsolateCommand extends IsolateCommand {
  const StopIsolateCommand();

  @override
  Map<String, dynamic> toMap() => {'command': 'stop'};
}

/// Sealed base class for all events emitted from Alignment Worker ➔ Main UI Thread.
sealed class IsolateEvent {
  const IsolateEvent();

  Map<String, dynamic> toMap();

  static IsolateEvent fromMap(Map map) {
    final event = map['event'] as String?;
    switch (event) {
      case 'highlight':
        return WordMatchedEvent(
          wordId: map['word_id'] as int,
          surahNumber: map['surah_number'] as int? ?? 0,
          score: (map['score'] as num?)?.toDouble() ?? 0.0,
          cleanAsr: map['clean_asr'] as String? ?? '',
          tajweedErrors: (map['tajweed_errors'] as List?)
              ?.map((e) => (e as Map).cast<String, dynamic>())
              .toList(),
          isRed: map['is_red'] as bool? ?? false,
          isNeutral: map['is_neutral'] as bool? ?? false,
          isUncertain: map['is_uncertain'] as bool? ?? false,
          errorLetters: (map['error_letters'] as List?)
              ?.map((e) => (e as num).toInt())
              .toList(),
          wordLetterCount: (map['word_letter_count'] as num?)?.toInt() ?? 0,
          expectedPhonemes: map['expected_phonemes'] as String? ?? '',
          startSec: (map['start_sec'] as num?)?.toDouble() ?? 0,
          endSec: (map['end_sec'] as num?)?.toDouble() ?? 0,
          isHaraka: map['is_haraka'] as bool? ?? false,
          isPauseHint: map['is_pause_hint'] as bool? ?? false,
        );

      case 'debug':
        return DebugLogEvent(
          message: map['message'] as String? ?? '',
          asrBuffer: map['asr_buffer'] as String? ?? '',
        );

      default:
        throw ArgumentError('Unknown IsolateEvent: $event');
    }
  }
}

class WordMatchedEvent extends IsolateEvent {
  final int wordId;
  final int surahNumber;
  final double score;
  final String cleanAsr;
  final List<Map<String, dynamic>>? tajweedErrors;
  final bool isRed;
  final bool isNeutral;
  final bool isUncertain;

  /// Consonant positions (0-based, in reading order) inside the word that
  /// were misread, for letter-level highlighting: those letters render
  /// red, the rest of the word amber. Empty/null = whole-word verdict.
  final List<int>? errorLetters;

  /// Number of consonant letters in the reference word (denominator for
  /// [errorLetters] positions).
  final int wordLetterCount;

  /// v29 mistake explanation: expected reference phonemes for the word,
  /// ASR stream seconds the word was spoken in, and whether the flag is
  /// a harakat (short vowel) mistake rather than a letter mistake.
  final String expectedPhonemes;
  final double startSec;
  final double endSec;
  final bool isHaraka;

  /// Tentative pause hint (unmatched speech at a speech pause), not a
  /// committed verdict: the UI clears it once recitation passes the
  /// word, including into a later ayah. Genuine letter/harakat amber
  /// verdicts never carry this flag and are never auto-cleared.
  final bool isPauseHint;

  const WordMatchedEvent({
    required this.wordId,
    this.surahNumber = 0,
    this.score = 0.0,
    required this.cleanAsr,
    this.tajweedErrors,
    this.isRed = false,
    this.isNeutral = false,
    this.isUncertain = false,
    this.errorLetters,
    this.wordLetterCount = 0,
    this.expectedPhonemes = '',
    this.startSec = 0,
    this.endSec = 0,
    this.isHaraka = false,
    this.isPauseHint = false,
  });

  @override
  Map<String, dynamic> toMap() => {
        'event': 'highlight',
        'word_id': wordId,
        'surah_number': surahNumber,
        'score': score,
        'clean_asr': cleanAsr,
        'tajweed_errors': tajweedErrors,
        'is_red': isRed,
        'is_neutral': isNeutral,
        'is_uncertain': isUncertain,
        'error_letters': errorLetters,
        'word_letter_count': wordLetterCount,
        'expected_phonemes': expectedPhonemes,
        'start_sec': startSec,
        'end_sec': endSec,
        'is_haraka': isHaraka,
        'is_pause_hint': isPauseHint,
      };
}

class DebugLogEvent extends IsolateEvent {
  final String message;
  final String asrBuffer;

  const DebugLogEvent({required this.message, required this.asrBuffer});

  @override
  Map<String, dynamic> toMap() => {
        'event': 'debug',
        'message': message,
        'asr_buffer': asrBuffer,
      };
}
