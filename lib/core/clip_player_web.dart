import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

/// Web clip playback via the WebAudio bridge in
/// web/js/correction_sound.js (`natluPlayWavClip`).
///
/// just_audio's web backend does not support StreamAudioSource, so
/// the recorded "your voice" WAV clip cannot play through it on
/// iPhone Safari. The JS bridge creates/resumes an AudioContext
/// inside the tap gesture, decodes the WAV with decodeAudioData and
/// plays it, resolving to the clip duration in seconds once
/// playback has started (or a negative value on failure).
@JS('natluPlayWavClip')
external JSPromise<JSNumber> _playWavClip(JSString base64);

@JS('natluStopWavClip')
external void _stopWavClip();

/// Starts playing [wavBytes]. Returns the clip duration in seconds
/// once playback has started, or null if it could not play.
Future<double?> playWavClip(Uint8List wavBytes) async {
  try {
    final duration =
        (await _playWavClip(base64Encode(wavBytes).toJS).toDart).toDartDouble;
    return duration > 0 ? duration : null;
  } catch (_) {
    return null;
  }
}

/// Stops the clip started by [playWavClip], including one that is
/// still decoding.
void stopWavClip() {
  try {
    _stopWavClip();
  } catch (_) {}
}
