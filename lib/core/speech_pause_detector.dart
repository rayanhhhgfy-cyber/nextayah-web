import 'dart:typed_data';

/// A simple energy-based pause hint, not a speech detector or error classifier.
/// Thresholds are conservative defaults and need microphone/noise calibration.
class SpeechPauseDetector {
  static const int sampleRate = 16000;
  static const double _voicePower = 0.015 * 0.015;
  static const double _silencePower = 0.008 * 0.008;
  static const int _minimumVoiceSamples = sampleRate ~/ 4;
  static const int _minimumSilenceSamples = sampleRate * 3 ~/ 2;
  int _voiceSamples = 0;
  int _silenceSamples = 0;
  bool _fired = false;

  bool add(Float32List samples) {
    if (samples.isEmpty) return false;
    double energy = 0;
    for (final value in samples) { energy += value * value; }
    final power = energy / samples.length;
    if (power >= _voicePower) {
      if (_fired) _voiceSamples = 0;
      _fired = false;
      _voiceSamples += samples.length;
      _silenceSamples = 0;
    } else if (power < _silencePower && _voiceSamples >= _minimumVoiceSamples && !_fired) {
      _silenceSamples += samples.length;
      if (_silenceSamples >= _minimumSilenceSamples) {
        _fired = true;
        return true;
      }
    } else if (power >= _silencePower) {
      _silenceSamples = 0;
    }
    return false;
  }

  void reset() { _voiceSamples = 0; _silenceSamples = 0; _fired = false; }
}
