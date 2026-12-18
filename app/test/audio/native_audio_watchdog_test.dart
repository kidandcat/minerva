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

  test('pause suspends the idle watchdog and output stream; resume restores playback to idle', () async {
    final audio = NativeAudio(idleGrace: const Duration(milliseconds: 50));
    final idles = <void>[];
    final outs = <(Float32List, int)>[];
    final subIdle = audio.idle.listen(idles.add);
    final subOut = audio.output.listen(outs.add);
    addTearDown(subIdle.cancel);
    addTearDown(subOut.cancel);
    await audio.start(playRate: 1000);

    await audio.play(voice(100));
    expect(audio.isPlaying, isTrue);
    expect(audio.isPaused, isFalse);

    await audio.pause();
    expect(audio.isPlaying, isTrue);
    expect(audio.isPaused, isTrue);
    expect(calls, contains('pause'));

    // Output frames while paused are suppressed; waiting well past play+grace does not trip watchdog.
    sink!.success({'t': 'out', 'd': Float32List.fromList([0.5]), 'sr': 1000});
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(outs, isEmpty);
    expect(idles, isEmpty);
    expect(audio.isPlaying, isTrue);
    expect(audio.isPaused, isTrue);

    // Resuming restores playback and normal idle completion.
    await audio.resume();
    expect(audio.isPaused, isFalse);
    expect(calls, contains('resume'));
    sink!.success({'t': 'out', 'd': Float32List.fromList([0.5]), 'sr': 1000});
    sink!.success({'t': 'idle'});
    await pumpEventQueue();
    expect(outs, hasLength(1));
    expect(idles, hasLength(1));
    expect(audio.isPlaying, isFalse);
    await audio.shutdown();
  });

  test('audio interruption cancels active playback, drops frames while interrupted, and restores on gain', () async {
    final audio = NativeAudio(idleGrace: const Duration(milliseconds: 50));
    final idles = <void>[];
    final events = <(bool, bool)>[];
    final subIdle = audio.idle.listen(idles.add);
    final subInt = audio.interruptions.listen(events.add);
    addTearDown(() async {
      await subIdle.cancel();
      await subInt.cancel();
    });
    await audio.start(playRate: 1000);

    await audio.play(voice(100));
    expect(audio.isPlaying, isTrue);

    // Incoming call interruption stops playback immediately and cancels the idle watchdog.
    sink!.success({'t': 'interrupted', 'active': true, 'permanent': false});
    await pumpEventQueue();
    expect(audio.interrupted, isTrue);
    expect(audio.isPlaying, isFalse);
    expect(idles, hasLength(1));
    expect(events, [(true, false)]);

    // Frames arriving during the call are dropped immediately (reporting idle) without calling native play.
    calls.clear();
    await audio.play(voice(50));
    await pumpEventQueue();
    expect(audio.isPlaying, isFalse);
    expect(idles, hasLength(2));
    expect(calls, isNot(contains('play')));

    // Call ends: interrupted clears and playback works again.
    sink!.success({'t': 'interrupted', 'active': false, 'permanent': false});
    await pumpEventQueue();
    expect(audio.interrupted, isFalse);
    expect(events, [(true, false), (false, false)]);

    await audio.play(voice(50));
    expect(audio.isPlaying, isTrue);
    expect(calls, contains('play'));
    await audio.shutdown();
  });
}
