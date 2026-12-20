import 'dart:async';
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart';

/// Non-web clip playback: the StreamAudioSource path that already
/// worked natively (just_audio web is the platform that cannot do
/// this, hence the WebAudio bridge in clip_player_web.dart).
class _BytesSource extends StreamAudioSource {
  _BytesSource(this.bytes);
  final Uint8List bytes;
  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    start ??= 0;
    end ??= bytes.length;
    return StreamAudioResponse(
      sourceLength: bytes.length,
      contentLength: end - start,
      offset: start,
      stream: Stream.value(bytes.sublist(start, end)),
      contentType: 'audio/wav',
    );
  }
}

final AudioPlayer _player = AudioPlayer();

/// Starts playing [wavBytes]. Returns the clip duration in seconds
/// once playback has started, or null if it could not play.
Future<double?> playWavClip(Uint8List wavBytes) async {
  try {
    await _player.stop();
    final duration = await _player.setAudioSource(_BytesSource(wavBytes));
    // play()'s future completes when playback ends; don't await it,
    // the caller only needs the duration to drive its UI state.
    unawaited(_player.play().catchError((_) {}));
    if (duration != null && duration > Duration.zero) {
      return duration.inMilliseconds / 1000;
    }
    // WAV fallback: 16kHz mono 16-bit PCM behind a 44-byte header.
    final seconds = (wavBytes.length - 44) / 32000;
    return seconds > 0 ? seconds : null;
  } catch (_) {
    return null;
  }
}

/// Stops the clip started by [playWavClip].
void stopWavClip() {
  unawaited(_player.stop().catchError((_) {}));
}
