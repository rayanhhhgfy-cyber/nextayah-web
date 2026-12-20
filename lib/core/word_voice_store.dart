import 'dart:async';
import 'dart:typed_data';

/// Per-word voice clips for mistake comparison (v29).
///
/// While recording, mic chunks (16kHz mono Float32) go into a rolling
/// buffer (last ~3 minutes). When the tracker flags a word, the clip
/// for that word is cut using the ASR phoneme timestamps for the word
/// and stored as WAV bytes keyed by (surah, ayah, wordIndex), so a
/// long-press on the mistaken word can play the reader's own voice
/// next to the sheikh's recitation. Everything stays on-device.
class WordVoiceStore {
  WordVoiceStore._();
  static final WordVoiceStore instance = WordVoiceStore._();

  static const int sampleRate = 16000;
  static const int _maxSamples = sampleRate * 180; // 3 minutes

  final List<Float32List> _chunks = [];
  int _totalSamples = 0;
  int _droppedSamples = 0;

  /// wordKey -> WAV bytes of the reader saying that word.
  final Map<int, Uint8List> _clips = {};

  /// v31: full 1.0s of context on BOTH sides of the word, so the
  /// reader can hear the word inside his recitation and confirm the
  /// clip really contains it (ASR timestamps can run early).
  static const double padBeforeSec = 1.0;
  static const double padAfterSec = 1.0;

  /// wordKey -> (startSec, endSec) ASR timing, kept so the clip can
  /// be re-cut once the +1s after the word has actually been
  /// recorded (at flag time it usually has not been yet).
  final Map<int, ({double start, double end})> _timings = {};
  final Map<int, Timer> _pendingCuts = {};

  void resetSession() {
    _chunks.clear();
    _totalSamples = 0;
    _droppedSamples = 0;
  }

  void addChunk(Float32List chunk) {
    if (chunk.isEmpty) return;
    _chunks.add(Float32List.fromList(chunk));
    _totalSamples += chunk.length;
    while (_totalSamples - _droppedSamples > _maxSamples &&
        _chunks.isNotEmpty) {
      _droppedSamples += _chunks.first.length;
      _chunks.removeAt(0);
    }
  }

  double get _nowSec => _totalSamples / sampleRate;

  /// Cut [startSec]..[endSec] (ASR stream seconds) into a WAV clip.
  /// Falls back to the last 2.5s when timestamps are unusable.
  Uint8List? cutClip(double startSec, double endSec) {
    if (_chunks.isEmpty) return null;
    var start = startSec - padBeforeSec;
    var end = endSec + padAfterSec;
    // Never past what was recorded: if he stopped, clip ends at stop.
    if (end > _nowSec) end = _nowSec;
    if (endSec <= 0 || end <= start || end > _nowSec + 2) {
      end = _nowSec;
      start = end - 2.5;
    }
    if (start < 0) start = 0;
    final startSample = (start * sampleRate).floor();
    final endSample = (end * sampleRate).ceil();
    if (endSample <= startSample) return null;

    final samples = Float32List(endSample - startSample);
    var pos = _droppedSamples;
    for (final chunk in _chunks) {
      final chunkEnd = pos + chunk.length;
      if (chunkEnd > startSample && pos < endSample) {
        final from = startSample > pos ? startSample - pos : 0;
        final to = endSample < chunkEnd ? endSample - pos : chunk.length;
        samples.setRange(
          pos + from - startSample,
          pos + to - startSample,
          chunk,
          from,
        );
      }
      pos = chunkEnd;
      if (pos >= endSample) break;
    }
    return _encodeWav(samples);
  }

  void storeClip(int wordKey, double startSec, double endSec) {
    _timings[wordKey] = (start: startSec, end: endSec);
    final clip = cutClip(startSec, endSec);
    if (clip != null) _clips[wordKey] = clip;
    // The +1s after the word is typically not recorded yet when the
    // word is flagged. Re-cut once it is (or after stop, up to the
    // last recorded sample) and keep that as the stored clip.
    _pendingCuts[wordKey]?.cancel();
    _pendingCuts[wordKey] =
        Timer(const Duration(milliseconds: 1250), () {
      _pendingCuts.remove(wordKey);
      final t = _timings[wordKey];
      if (t == null) return;
      final full = cutClip(t.start, t.end);
      if (full != null) _clips[wordKey] = full;
    });
  }

  Uint8List? clipFor(int wordKey) {
    // Re-cut live from the rolling buffer when possible so the clip
    // always carries the full -1s/+1s recorded so far.
    final t = _timings[wordKey];
    if (t != null && _chunks.isNotEmpty) {
      final fresh = cutClip(t.start, t.end);
      if (fresh != null && fresh.length >= (_clips[wordKey]?.length ?? 0)) {
        _clips[wordKey] = fresh;
        return fresh;
      }
    }
    return _clips[wordKey];
  }

  static Uint8List _encodeWav(Float32List samples) {
    final dataBytes = samples.length * 2;
    final out = ByteData(44 + dataBytes);
    void str(int offset, String s) {
      for (var i = 0; i < s.length; i++) {
        out.setUint8(offset + i, s.codeUnitAt(i));
      }
    }

    str(0, 'RIFF');
    out.setUint32(4, 36 + dataBytes, Endian.little);
    str(8, 'WAVEfmt ');
    out.setUint32(16, 16, Endian.little);
    out.setUint16(20, 1, Endian.little); // PCM
    out.setUint16(22, 1, Endian.little); // mono
    out.setUint32(24, sampleRate, Endian.little);
    out.setUint32(28, sampleRate * 2, Endian.little);
    out.setUint16(32, 2, Endian.little);
    out.setUint16(34, 16, Endian.little);
    str(36, 'data');
    out.setUint32(40, dataBytes, Endian.little);
    for (var i = 0; i < samples.length; i++) {
      final v = (samples[i].clamp(-1.0, 1.0) * 32767).round();
      out.setInt16(44 + i * 2, v, Endian.little);
    }
    return out.buffer.asUint8List();
  }
}
