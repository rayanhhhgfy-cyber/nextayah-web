import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// A tentative tracker flag, not a verified mistake or pronunciation verdict.
class ReviewMarker {
  const ReviewMarker({required this.surah, required this.ayah,
    required this.wordIndex, required this.status});
  final int surah;
  final int ayah;
  final int wordIndex;
  /// 2 = possible pronunciation, 3 = possible word issue, 5 = unclear pause.
  final int status;

  Map<String, int> toJson() => {'surah': surah, 'ayah': ayah,
    'wordIndex': wordIndex, 'status': status};

  static ReviewMarker? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final s = raw['surah'], a = raw['ayah'], w = raw['wordIndex'], status = raw['status'];
    if (s is! int || s < 1 || s > 114 || a is! int || a < 1 || a > 286 ||
        w is! int || w < 0 || w > 255 || (status != 2 && status != 3 && status != 5)) return null;
    return ReviewMarker(surah: s, ayah: a, wordIndex: w, status: status as int);
  }
}

/// A recording interval and tentative, locally collected tracker observations.
class RecitationSession {
  const RecitationSession(
      {required this.startedAt,
      required this.endedAt,
      required this.startSurah,
      required this.startAyah,
      this.observedWords,
      this.reviewMarkers = const [],
      this.reviewMarkersTruncated = false});

  final DateTime startedAt;
  final DateTime endedAt;
  final int startSurah;
  final int startAyah;
  /// Number of distinct coordinates the local tracker marked green or yellow.
  /// Not a count of verified correctly recited words; null in older sessions.
  final int? observedWords;
  final List<ReviewMarker> reviewMarkers;
  final bool reviewMarkersTruncated;

  Duration get duration => endedAt.difference(startedAt);

  Map<String, Object> toJson() => {
        'startedAt': startedAt.toUtc().toIso8601String(),
        'endedAt': endedAt.toUtc().toIso8601String(),
        'startSurah': startSurah,
        'startAyah': startAyah,
        if (observedWords != null) 'observedWords': observedWords!,
        'reviewMarkers': reviewMarkers.map((item) => item.toJson()).toList(),
        'reviewMarkersTruncated': reviewMarkersTruncated,
      };

  static RecitationSession? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final start = DateTime.tryParse('${raw['startedAt']}');
    final end = DateTime.tryParse('${raw['endedAt']}');
    final surah = raw['startSurah'];
    final ayah = raw['startAyah'];
    if (start == null ||
        end == null ||
        end.isBefore(start) ||
        surah is! int ||
        surah < 1 ||
        surah > 114 ||
        ayah is! int ||
        ayah < 1) {
      return null;
    }
    final words = raw['observedWords'];
    final markers = raw['reviewMarkers'];
    return RecitationSession(
      startedAt: start, endedAt: end, startSurah: surah, startAyah: ayah,
      observedWords: words is int && words >= 0 ? words : null,
      reviewMarkers: markers is List
          ? markers.take(200).map(ReviewMarker.fromJson).whereType<ReviewMarker>().toList()
          : const [],
      reviewMarkersTruncated: raw['reviewMarkersTruncated'] == true,
    );
  }
}

/// Local, bounded recording history. Audio and transcripts are never stored.
class RecitationHistory {
  RecitationHistory._();
  static final instance = RecitationHistory._();
  static const _key = 'recitation_sessions_v1';
  static const _maximumSessions = 100;
  Future<void> _pending = Future.value();

  Future<List<RecitationSession>> _read() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .map(RecitationSession.fromJson)
          .whereType<RecitationSession>()
          .toList();
    } on FormatException {
      return [];
    }
  }

  Future<List<RecitationSession>> load() async {
    await _pending;
    return _read();
  }

  Future<void> add(RecitationSession session) => _enqueue(() async {
        final items = await _read();
        items.insert(0, session);
        if (items.length > _maximumSessions)
          items.removeRange(_maximumSessions, items.length);
        final prefs = await SharedPreferences.getInstance();
        if (!await prefs.setString(
            _key, jsonEncode(items.map((e) => e.toJson()).toList()))) {
          throw StateError('Could not save recitation history');
        }
      });

  Future<void> clear() => _enqueue(() async {
        final prefs = await SharedPreferences.getInstance();
        if (!await prefs.remove(_key))
          throw StateError('Could not clear recitation history');
      });

  Future<void> _enqueue(Future<void> Function() operation) {
    final result = _pending.then((_) => operation());
    // Keep the queue usable after an error while still returning it to the caller.
    _pending = result.catchError((Object _) {});
    return result;
  }
}
