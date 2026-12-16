import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:record_platform_interface/record_platform_interface.dart';
import 'package:recite_quran/audio/audio_processor_web.dart';

class FakeRecordPlatform extends RecordPlatform {
  bool permission = true;
  Completer<bool>? pendingPermission;
  Completer<void>? pendingStart;
  int startCalls = 0;
  bool failStart = false;
  bool recording = false;
  int disposals = 0;
  int stops = 0;
  final StreamController<Uint8List> chunks = StreamController.broadcast();
  final StreamController<RecordStop> stopped = StreamController.broadcast();

  @override
  Future<void> create(String recorderId) async {}
  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      pendingPermission == null ? permission : await pendingPermission!.future;
  @override
  Future<Stream<Uint8List>> startStream(String recorderId, RecordConfig config) async {
    startCalls++;
    if (pendingStart != null) await pendingStart!.future;
    if (failStart) throw StateError('device failure');
    recording = true;
    return chunks.stream;
  }
  @override
  Future<bool> isRecording(String recorderId) async => recording;
  @override
  Future<String?> stop(String recorderId) async { recording = false; stops++; return null; }
  @override
  Future<void> dispose(String recorderId) async { disposals++; }
  @override
  Stream<RecordState> onStateChanged(String recorderId) => const Stream.empty();
  @override
  Stream<RecordStop> onStopped(String recorderId) => stopped.stream;
  @override
  void setOnConfigChanged(String recorderId, void Function(RecordConfig)? handler) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeRecordPlatform platform;
  late RecordPlatform original;
  late AudioProcessor processor;
  setUp(() {
    original = RecordPlatform.instance;
    platform = FakeRecordPlatform();
    RecordPlatform.instance = platform;
    processor = AudioProcessor();
  });
  tearDown(() async {
    await processor.stop();
    await platform.chunks.close();
    await platform.stopped.close();
    RecordPlatform.instance = original;
  });

  test('permission denial fails and disposes recorder', () async {
    platform.permission = false;
    await expectLater(processor.start(onChunk: (_, __) {}), throwsStateError);
    expect(platform.recording, isFalse);
    expect(platform.disposals, 1);
  });

  test('device startup failure propagates and disposes recorder', () async {
    platform.failStart = true;
    await expectLater(processor.start(onChunk: (_, __) {}), throwsStateError);
    expect(platform.recording, isFalse);
    expect(platform.disposals, 1);
  });

  test('successful recording stops and releases recorder', () async {
    await processor.start(onChunk: (_, __) {});
    expect(platform.recording, isTrue);
    await processor.stop();
    expect(platform.recording, isFalse);
    expect(platform.stops, 1);
    expect(platform.disposals, 1);
  });
  test('unexpected device stop notifies once and intentional stop is silent', () async {
    var interruptions = 0;
    await processor.start(onChunk: (_, __) {}, onInterrupted: () => interruptions++);
    platform.stopped.add(const RecordStop(reason: RecordStopReason.routeChange));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    platform.stopped.add(const RecordStop(reason: RecordStopReason.error));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(interruptions, 1);
    await processor.stop();
    expect(interruptions, 1);
  });

  test('stream error notifies and releases on stop', () async {
    var interruptions = 0;
    await processor.start(onChunk: (_, __) {}, onInterrupted: () => interruptions++);
    platform.chunks.addError(StateError('disconnected'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(interruptions, 1);
    await processor.stop();
    expect(platform.recording, isFalse);
    expect(platform.disposals, 1);
  });

  test('cancelled pending permission never starts a stream', () async {
    platform.pendingPermission = Completer<bool>();
    var wanted = true;
    final operation = processor.start(onChunk: (_, __) {}, shouldContinue: () => wanted);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    wanted = false;
    platform.pendingPermission!.complete(true);
    await expectLater(operation, throwsStateError);
    expect(platform.startCalls, 0);
    expect(platform.recording, isFalse);
    expect(platform.disposals, 1);
  });

  test('cancelled pending stream closes a late-acquired device', () async {
    platform.pendingStart = Completer<void>();
    var wanted = true;
    final operation = processor.start(onChunk: (_, __) {}, shouldContinue: () => wanted);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(platform.startCalls, 1);
    wanted = false;
    platform.pendingStart!.complete();
    await expectLater(operation, throwsStateError);
    expect(platform.recording, isFalse);
    expect(platform.stops, 1);
    expect(platform.disposals, 1);
  });

}
