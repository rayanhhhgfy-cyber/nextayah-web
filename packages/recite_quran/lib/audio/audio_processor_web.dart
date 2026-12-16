// lib/audio/audio_processor_web.dart
import 'dart:async';
import 'dart:developer';
import 'dart:typed_data';
import 'package:record/record.dart';

class AudioProcessor {
  static const int recordSampleRate = 16000;
  static const int numChannels = 1;

  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _subscription;
  StreamSubscription<RecordStop>? _stoppedSubscription;
  bool _isRecording = false;

  Future<bool> hasPermission() async {
    final recorder = _recorder ?? AudioRecorder();
    try {
      return await recorder.hasPermission();
    } catch (e) {
      log('AudioProcessor Web permission check error: $e');
      return false;
    }
  }

  Future<void> start({
    required void Function(Float32List chunk, bool isFinal) onChunk,
    void Function()? onInterrupted,
    bool Function()? shouldContinue,
  }) async {
    await stop();
    _recorder = AudioRecorder();
    try {
      final hasPerm = await _recorder!.hasPermission();
      if (!hasPerm) {
        throw StateError('Microphone permission was not granted.');
      }
      if (shouldContinue != null && !shouldContinue()) {
        throw StateError('Microphone request cancelled.');
      }
      final stream = await _recorder!.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: recordSampleRate,
          numChannels: numChannels,
          // Do not silently pause forever when the input device disappears.
          audioRouteChange: AudioRouteChangeMode.stop,
        ),
      );
      if (shouldContinue != null && !shouldContinue()) {
        throw StateError('Microphone request cancelled.');
      }
      _isRecording = true;
      void interrupted() {
        if (!_isRecording) return;
        _isRecording = false;
        onInterrupted?.call();
      }
      _stoppedSubscription = _recorder!.onStopped().listen((_) => interrupted(),
          onError: (Object _) => interrupted());
      _subscription = stream.listen((Uint8List chunk) {
        if (!_isRecording) return;
        final float32 = _pcm16ToFloat32(chunk);
        onChunk(float32, false);
      }, onError: (Object _) => interrupted(), onDone: interrupted,
          cancelOnError: true);
    } catch (e, stack) {
      log('AudioProcessor start error: $e\n$stack');
      // A denial or device failure is not a successful recording. Clean up
      // even if startStream partially opened the browser device.
      try { await stop(); } catch (_) {}
      rethrow;
    }
  }

  static Float32List _pcm16ToFloat32(Uint8List pcm16) {
    final sampleCount = pcm16.length ~/ 2;
    final out = Float32List(sampleCount);
    final byteData = ByteData.sublistView(pcm16);
    for (int i = 0; i < sampleCount; i++) {
      final sample16 = byteData.getInt16(i * 2, Endian.little);
      out[i] = sample16 / 32768.0;
    }
    return out;
  }

  void clearBuffer() {
    // Left for compatibility with Orchestrator (matches audio_processor_io.dart)
  }

  Future<void> stop() async {
    _isRecording = false;
    await _stoppedSubscription?.cancel();
    _stoppedSubscription = null;
    await _subscription?.cancel();
    _subscription = null;
    try {
      if (_recorder != null && await _recorder!.isRecording()) {
        await _recorder!.stop();
      }
    } catch (_) {}
    await _recorder?.dispose();
    _recorder = null;
  }
}
