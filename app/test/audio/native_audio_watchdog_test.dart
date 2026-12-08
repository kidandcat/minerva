import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/audio/native_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const audioChannel = MethodChannel('minerva/audio');
  const audioEvents = EventChannel('minerva/audio_events');

  late List<String> calls;
  MockStreamHandlerEventSink? sink;

  setUp(() {
    calls = [];
    sink = null;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      calls.add(call.method);
      if (call.method == 'start') return 'in=48000Hz/1ch play=1000Hz';
      return null;
    });
    messenger.setMockStreamHandler(
      audioEvents,
      MockStreamHandler.inline(onListen: (args, events) => sink = events, onCancel: (args) => sink = null),
    );
  });

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(audioChannel, null);
    messenger.setMockStreamHandler(audioEvents, null);
  });

  // 1000 Hz: 50 samples are 50 ms of voice.
  Float32List voice(int ms) => Float32List(ms);

  test('no idle from the engine (it was stopped under the player): the watchdog ends the playback', () async {
    final audio = NativeAudio(idleGrace: const Duration(milliseconds: 50));
    final idles = <void>[];
    final sub = audio.idle.listen(idles.add);
    addTearDown(sub.cancel);
    await audio.start(playRate: 1000);

    await audio.play(voice(50));
    expect(audio.isPlaying, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(audio.isPlaying, isTrue, reason: 'still within the voice plus the grace');

    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(audio.isPlaying, isFalse);
    expect(idles, hasLength(1));
    expect(calls, contains('stop'));
    await audio.shutdown();
  });

  test('a real idle cancels the watchdog; a longer queue moves it later', () async {
    final audio = NativeAudio(idleGrace: const Duration(milliseconds: 50));
    final idles = <void>[];
    final sub = audio.idle.listen(idles.add);
    addTearDown(sub.cancel);
    await audio.start(playRate: 1000);

    await audio.play(voice(50));
    sink!.success({'t': 'idle'});
    await pumpEventQueue();
    expect(audio.isPlaying, isFalse);
    expect(idles, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(idles, hasLength(1), reason: 'the watchdog was cancelled');
    expect(calls, isNot(contains('stop')));

    // Two chunks back to back: the second one's end counts.
    await audio.play(voice(100));
    await audio.play(voice(100));
    await Future<void>.delayed(const Duration(milliseconds: 170));
    expect(audio.isPlaying, isTrue, reason: '200 ms of voice + 50 ms of grace not over yet');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(audio.isPlaying, isFalse);
    expect(idles, hasLength(2));
    await audio.shutdown();
  });
}
