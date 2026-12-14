import 'dart:typed_data';

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/desktop_window.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/audio/native_audio.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/telegram/telegram.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/speaker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const audioChannel = MethodChannel('minerva/audio');
  const audioEvents = EventChannel('minerva/audio_events');
  const windowChannel = MethodChannel('minerva/window');

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(audioChannel, null);
    messenger.setMockStreamHandler(audioEvents, null);
    messenger.setMockMethodCallHandler(windowChannel, null);
  });

  test('NativeAudio.setMicMuted drops mic events while keeping output playback running', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <(String, Object?)>[];
    MockStreamHandlerEventSink? sink;

    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      calls.add((call.method, call.arguments));
      if (call.method == 'start') return 'in=48000Hz/9ch play=44100Hz';
      return null;
    });
    messenger.setMockStreamHandler(
      audioEvents,
      MockStreamHandler.inline(
        onListen: (args, events) => sink = events,
        onCancel: (args) => sink = null,
      ),
    );

    final audio = NativeAudio();
    final micFrames = <Float32List>[];
    final outFrames = <(Float32List, int)>[];
    final idleEvents = <void>[];
    final subs = [
      audio.mic.listen(micFrames.add),
      audio.output.listen(outFrames.add),
      audio.idle.listen(idleEvents.add),
    ];
    addTearDown(() async {
      for (final s in subs) {
        await s.cancel();
      }
    });

    await audio.start(playRate: 44100);
    expect(sink, isNotNull);

    // Unmuted: mic frames arrive normally.
    sink!.success({'t': 'mic', 'd': Float32List.fromList([0.1, 0.2])});
    await pumpEventQueue();
    expect(micFrames, hasLength(1));

    // Mute mic only: native call sent, mic frames dropped, output & play still work.
    await audio.setMicMuted(true);
    expect(audio.micMuted, isTrue);
    expect(calls.last, ('setMicMuted', true));

    sink!.success({'t': 'mic', 'd': Float32List.fromList([0.3, 0.4])});
    sink!.success({'t': 'out', 'd': Float32List.fromList([0.5, 0.6]), 'sr': 44100});
    await audio.play(Float32List.fromList([0.25, -0.25]));
    sink!.success({'t': 'idle'});
    await pumpEventQueue();

    expect(micFrames, hasLength(1), reason: 'mic frames must be dropped while mic is muted');
    expect(outFrames, hasLength(1), reason: 'speaker output events must continue while mic is muted');
    expect(idleEvents, hasLength(1));
    expect(calls.any((c) => c.$1 == 'play'), isTrue);

    // Unmute mic: mic frames resume immediately.
    await audio.setMicMuted(false);
    expect(audio.micMuted, isFalse);
    expect(calls.last, ('setMicMuted', false));

    sink!.success({'t': 'mic', 'd': Float32List.fromList([0.7, 0.8])});
    await pumpEventQueue();
    expect(micFrames, hasLength(2));
  });

  test('DesktopWindow.setMicMuted sends state and toggleMicMute invokes callback', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <(String, Object?)>[];

    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      calls.add((call.method, call.arguments));
      if (call.method == 'state') {
        return {'open': true, 'overlay': false, 'reason': 'phone', 'insets': [0, 0, 0, 0], 'panel': [0, 0, 800, 600]};
      }
      if (call.method == 'outputSilent') return false;
      return null;
    });

    final window = DesktopWindow();
    addTearDown(window.dispose);
    var toggles = 0;
    window.onToggleMicMute = () => toggles++;
    await window.init();

    await window.setMicMuted(true);
    await window.setMicMuted(false);
    expect(calls.where((c) => c.$1 == 'setMicMuted').toList(), [('setMicMuted', true), ('setMicMuted', false)]);

    // Simulate native menu bar / context menu calling toggleMicMute.
    await messenger.handlePlatformMessage(
      windowChannel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('toggleMicMute')),
      (_) {},
    );
    expect(toggles, 1);
  });

  test('Assistant.toggleMicMute mutes mic without setting output muted or Telegram [muted]', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final audioCalls = <(String, Object?)>[];
    final windowCalls = <(String, Object?)>[];

    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      audioCalls.add((call.method, call.arguments));
      return null;
    });
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      windowCalls.add((call.method, call.arguments));
      return null;
    });

    final assistant = Assistant(models: ModelStore());
    addTearDown(assistant.dispose);
    final vadModes = <bool>[];
    final forwardedMic = <Float32List>[];
    assistant.setVadOnlyForTest = vadModes.add;
    assistant.addListenerAudioForTest = forwardedMic.add;
    var notifications = 0;
    assistant.addListener(() => notifications++);

    expect(assistant.micMuted, isFalse);
    expect(assistant.muted, isFalse);

    assistant.toggleMicMute();
    await pumpEventQueue();
    expect(assistant.micMuted, isTrue);
    expect(assistant.presence.micMuted, isTrue);
    expect(assistant.audio.micMuted, isFalse, reason: 'capture stays open for VAD-only polite listening');
    expect(assistant.muted, isFalse, reason: 'mic mute must never trigger output [muted] mode');
    expect(assistant.presence.muted, isFalse);
    expect(
      Telegram.turnTag(telegram: false, muted: assistant.muted, reachable: true, phone: '', mutedNote: '[muted]'),
      '',
    );
    expect(audioCalls, isEmpty);
    expect(vadModes, [true]);
    expect(windowCalls, [('setMicMuted', true)]);
    expect(notifications, 1);

    // Mic audio still reaches the listener (for VAD) while muted, without driving orb energy.
    final loud = Float32List(512)..fillRange(0, 512, 0.5);
    assistant.handleMicForTest(loud);
    expect(forwardedMic, hasLength(1));
    expect(assistant.presence.level, 0);

    // Calling setMicMuted(true) again is a no-op.
    assistant.setMicMuted(true);
    expect(notifications, 1);

    assistant.toggleMicMute();
    await pumpEventQueue();
    expect(assistant.micMuted, isFalse);
    expect(assistant.presence.micMuted, isFalse);
    expect(assistant.audio.micMuted, isFalse);
    expect(vadModes, [true, false]);
    expect(windowCalls.last, ('setMicMuted', false));
    expect(notifications, 2);
  });

  test('Assistant.presenceModeFor rests in idle when micMuted, while thinking/speaking take precedence', () {
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: false,
        muted: false,
        micMuted: false,
      ),
      PresenceMode.listening,
    );
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: false,
        muted: false,
        micMuted: true,
      ),
      PresenceMode.idle,
    );
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: true,
        muted: false,
        micMuted: true,
      ),
      PresenceMode.thinking,
    );
    expect(
      Assistant.presenceModeFor(
        playing: true,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: false,
        muted: false,
        micMuted: true,
      ),
      PresenceMode.speaking,
    );
  });

  group('Assistant mic mute flushes in-progress speech', () {
    Utterance utterance(String text, {double seconds = 1.2}) {
      final now = DateTime.now();
      return Utterance(text, seconds, now, now);
    }

    test('flushes and sends speech in progress instead of discarding it, while staying muted', () async {
      final assistant = Assistant(models: ModelStore());
      addTearDown(assistant.dispose);
      final asked = <String>[];
      var flushes = 0;
      final flushDone = Completer<void>();
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () {
        flushes++;
        return flushDone.future;
      };

      // User starts speaking and presses mute before VAD silence closes the utterance.
      assistant.handleHeardForTest(SpeechStarted());
      expect(assistant.userSpeakingForTest, isTrue);

      assistant.toggleMicMute();
      expect(assistant.micMuted, isTrue);
      expect(flushes, 1);
      expect(assistant.userSpeakingForTest, isTrue, reason: 'wait for the flushed utterance before clearing');

      // The flushed utterance arrives from the listener isolate while micMuted is already true.
      assistant.handleHeardForTest(utterance('dime qué hora es'));
      flushDone.complete();
      await pumpEventQueue();

      expect(asked, ['dime qué hora es']);
      expect(assistant.lastHeard, 'dime qué hora es');
      expect(assistant.micMuted, isTrue);
      expect(assistant.userSpeakingForTest, isFalse);

      // Events arriving after the flush completed while still muted are ignored.
      assistant.handleHeardForTest(utterance('ruido posterior'));
      expect(asked, ['dime qué hora es']);
    });

    test('muting during silence flushes cleanly without sending anything empty', () async {
      final assistant = Assistant(models: ModelStore());
      addTearDown(assistant.dispose);
      final asked = <String>[];
      var flushes = 0;
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () async {
        flushes++;
      };

      assistant.toggleMicMute();
      await pumpEventQueue();

      expect(assistant.micMuted, isTrue);
      expect(flushes, 1);
      expect(asked, isEmpty);
      expect(assistant.userSpeakingForTest, isFalse);
    });

    test('muting after SpeechStarted with no intelligible speech clears speaking state and sends nothing', () async {
      final assistant = Assistant(models: ModelStore());
      addTearDown(assistant.dispose);
      final asked = <String>[];
      final flushDone = Completer<void>();
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () => flushDone.future;

      assistant.handleHeardForTest(SpeechStarted());
      assistant.toggleMicMute();
      expect(assistant.userSpeakingForTest, isTrue);

      // Listener emits SpeechDropped (or empty utterance) and finishes flushing.
      assistant.handleHeardForTest(SpeechDropped());
      flushDone.complete();
      await pumpEventQueue();

      expect(asked, isEmpty);
      expect(assistant.userSpeakingForTest, isFalse);
      expect(assistant.micMuted, isTrue);
    });

    test('wake-word mode preserves armed wake word for the flushed utterance, then resets it', () async {
      final assistant = Assistant(models: ModelStore())..wakeMode = WakeMode.on;
      addTearDown(assistant.dispose);
      final asked = <String>[];
      var flushCompleter = Completer<void>();
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () => flushCompleter.future;

      // User said "Minerva" earlier (arming wake word), then spoke a command and hit mute.
      assistant.handleHeardForTest(utterance('Minerva', seconds: 0.6));
      expect(asked, isEmpty);

      assistant.handleHeardForTest(SpeechStarted());
      assistant.toggleMicMute();
      assistant.handleHeardForTest(utterance('pon un temporizador de cinco minutos'));
      flushCompleter.complete();
      await pumpEventQueue();

      expect(asked, ['pon un temporizador de cinco minutos']);

      // Unmute, say "Minerva" alone and hit mute before anything follows: must not chime or stay armed.
      assistant.toggleMicMute();
      flushCompleter = Completer<void>();
      final cuesBefore = assistant.presence.cueSeq;
      assistant.toggleMicMute();
      assistant.handleHeardForTest(utterance('Minerva', seconds: 0.6));
      flushCompleter.complete();
      await pumpEventQueue();

      expect(asked, ['pon un temporizador de cinco minutos']);
      expect(assistant.presence.cueSeq, cuesBefore);
      // Unmuting afterwards does not accept an un-prefixed phrase (wake word was reset).
      assistant.toggleMicMute();
      assistant.handleHeardForTest(utterance('hola a todos'));
      expect(asked, ['pon un temporizador de cinco minutos']);
    });

    test('unmuting before the mute flush finishes keeps both the flushed utterance and unmuted state', () async {
      final assistant = Assistant(models: ModelStore())..wakeMode = WakeMode.on;
      addTearDown(assistant.dispose);
      final asked = <String>[];
      final flushDone = Completer<void>();
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () => flushDone.future;

      assistant.handleHeardForTest(SpeechStarted());
      assistant.toggleMicMute();
      expect(assistant.micMuted, isTrue);

      // Immediately unmute while the flush is still transcribing.
      assistant.toggleMicMute();
      expect(assistant.micMuted, isFalse);

      // Flushed utterance arrives, then flush completes.
      assistant.handleHeardForTest(utterance('Minerva qué tiempo hace'));
      flushDone.complete();
      await pumpEventQueue();

      expect(asked, ['qué tiempo hace']);
      expect(assistant.micMuted, isFalse);

      // Subsequent speech after unmute still works normally.
      assistant.handleHeardForTest(utterance('Minerva gracias'));
      expect(asked, ['qué tiempo hace', 'gracias']);
    });
  });

  group('Assistant polite speech while micMuted', () {
    const normalSilence = Duration(milliseconds: 30);
    const silence = Duration(milliseconds: 110);

    Utterance utterance(String text, {double seconds = 1.2}) {
      final now = DateTime.now();
      return Utterance(text, seconds, now, now);
    }

    Future<(Assistant, List<String>)> startAudioAssistant() async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final audioCalls = <String>[];
      messenger.setMockMethodCallHandler(audioChannel, (call) async {
        audioCalls.add(call.method);
        if (call.method == 'start') return 'in=48000Hz/1ch play=1000Hz';
        return null;
      });
      messenger.setMockStreamHandler(
        audioEvents,
        MockStreamHandler.inline(onListen: (args, events) {}, onCancel: (args) {}),
      );
      messenger.setMockMethodCallHandler(windowChannel, (call) async => null);

      final assistant = Assistant(
        models: ModelStore(),
        speechSilence: normalSilence,
        mutedSpeechSilence: silence,
      );
      addTearDown(() async {
        await assistant.audio.shutdown();
        assistant.dispose();
      });
      await assistant.audio.start(playRate: 1000);
      return (assistant, audioCalls);
    }

    test('default silence durations keep 600 ms unmuted and use random 3–6 s retry backoff', () {
      final assistant = Assistant(models: ModelStore(), retryRandom: math.Random(123));
      addTearDown(assistant.dispose);
      expect(assistant.speechSilence, const Duration(milliseconds: 600));
      expect(assistant.mutedSpeechSilenceMin, const Duration(seconds: 3));
      expect(assistant.mutedSpeechSilenceMax, const Duration(seconds: 6));

      final samples = {for (var i = 0; i < 30; i++) assistant.nextRetrySilence()};
      for (final d in samples) {
        expect(d.inMilliseconds, inInclusiveRange(3000, 6000));
      }
      expect(samples.length, greaterThan(10));
    });

    test('waits before speaking while someone is talking in micMuted, then speaks after silence', () async {
      final (assistant, _) = await startAudioAssistant();
      final spoken = <String>[];
      final asked = <String>[];
      final vadModes = <bool>[];
      assistant.speakForTest = (gen, text, lang) => spoken.add(text);
      assistant.askForTest = asked.add;
      assistant.setVadOnlyForTest = vadModes.add;
      assistant.flushListenerForTest = () async {};

      assistant.setMicMuted(true);
      await pumpEventQueue();
      expect(vadModes, [true]);

      // Somebody starts talking in the room (VAD-only SpeechStarted).
      assistant.handleHeardForTest(SpeechStarted());
      expect(assistant.userSpeakingForTest, isTrue);

      // Minerva has a reply/notice ready to speak: must hold it until silence.
      assistant.sayForTest('El worker terminó.');
      assistant.sayForTest('Todo está listo.');
      expect(spoken, isEmpty);
      expect(assistant.speechHoldingForTest, isTrue);
      expect(assistant.busy, isTrue);

      // Speech ends, then someone speaks again before silence elapses: timer resets.
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(silence ~/ 2);
      expect(spoken, isEmpty);
      assistant.handleHeardForTest(SpeechStarted());
      await Future<void>.delayed(silence * 2);
      expect(spoken, isEmpty);

      // Genuine silence returns: must wait past normalSilence and speak after mutedSpeechSilence.
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(normalSilence * 2);
      expect(spoken, isEmpty, reason: 'micMuted must wait mutedSpeechSilence, not normalSilence');
      await Future<void>.delayed(silence);
      expect(spoken, ['El worker terminó.', 'Todo está listo.']);
      expect(assistant.speechHoldingForTest, isFalse);
      expect(asked, isEmpty, reason: 'no commands may be dispatched while micMuted');
    });

    test('waits for remaining muted silence when a reply becomes ready right after someone pauses', () async {
      final (assistant, _) = await startAudioAssistant();
      final spoken = <String>[];
      assistant.speakForTest = (gen, text, lang) => spoken.add(text);
      assistant.flushListenerForTest = () async {};

      assistant.setMicMuted(true);
      await pumpEventQueue();

      // Someone talks and pauses; SpeechDropped arrives before the reply is ready.
      assistant.handleHeardForTest(SpeechStarted());
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(normalSilence);

      // Reply becomes ready during the pause: must still wait the rest of mutedSpeechSilence.
      assistant.sayForTest('Resumen listo.');
      expect(spoken, isEmpty);
      expect(assistant.speechHoldingForTest, isTrue);

      // Speaker resumes talking during the pause: cancels timer and waits again.
      assistant.handleHeardForTest(SpeechStarted());
      await Future<void>.delayed(silence * 2);
      expect(spoken, isEmpty);

      // Genuine silence after the speaker finishes: Minerva finally speaks.
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(normalSilence * 2);
      expect(spoken, isEmpty);
      await Future<void>.delayed(silence);
      expect(spoken, ['Resumen listo.']);
    });

    test('pauses playback immediately on barge-in in micMuted, queues incoming TTS, and resumes after silence', () async {
      final (assistant, audioCalls) = await startAudioAssistant();
      final spoken = <String>[];
      final asked = <String>[];
      assistant.speakForTest = (gen, text, lang) => spoken.add(text);
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () async {};

      assistant.setMicMuted(true);
      await pumpEventQueue();

      // Minerva starts speaking a two-sentence reply.
      final gen = assistant.generationForTest;
      assistant.sayForTest('Primera frase.');
      assistant.sayForTest('Segunda frase.');
      expect(spoken, ['Primera frase.', 'Segunda frase.']);

      // First sentence finishes TTS and starts playing.
      assistant.handleSpeechForTest(Speech(gen, 'Primera frase.', Float32List(200)));
      await pumpEventQueue();
      expect(assistant.audio.isPlaying, isTrue);
      expect(assistant.audio.isPaused, isFalse);
      expect(audioCalls.where((c) => c == 'play'), hasLength(1));

      // Somebody starts talking over Minerva while micMuted: pause immediately without cancelling!
      assistant.handleHeardForTest(SpeechStarted());
      await pumpEventQueue();
      expect(assistant.speechPausedForTest, isTrue);
      expect(assistant.audio.isPaused, isTrue);
      expect(assistant.generationForTest, gen, reason: 'reply must not be cancelled or discarded');
      expect(audioCalls, contains('pause'));
      expect(audioCalls, isNot(contains('stop')));

      // Second sentence finishes TTS while paused: queued instead of played over the speaker.
      assistant.handleSpeechForTest(Speech(gen, 'Segunda frase.', Float32List(200)));
      await pumpEventQueue();
      expect(audioCalls.where((c) => c == 'play'), hasLength(1));

      // Person finishes talking, pauses briefly, then speaks again: still paused.
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(silence ~/ 2);
      expect(assistant.speechPausedForTest, isTrue);
      assistant.handleHeardForTest(SpeechStarted());
      await Future<void>.delayed(silence * 2);
      expect(assistant.speechPausedForTest, isTrue);
      expect(audioCalls, isNot(contains('resume')));

      // Person finally stops talking: must stay paused past normalSilence, then resume after mutedSpeechSilence.
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(normalSilence * 2);
      expect(assistant.speechPausedForTest, isTrue, reason: 'resume must wait mutedSpeechSilence, not normalSilence');
      expect(audioCalls, isNot(contains('resume')));
      await Future<void>.delayed(silence);
      expect(assistant.speechPausedForTest, isFalse);
      expect(assistant.audio.isPaused, isFalse);
      expect(audioCalls, contains('resume'));
      expect(audioCalls.where((c) => c == 'play'), hasLength(2));
      expect(audioCalls.indexOf('resume'), lessThan(audioCalls.lastIndexOf('play')));
      expect(asked, isEmpty);
    });

    test('pauses TTS chunk arriving after someone starts talking mid-synthesis in micMuted', () async {
      final (assistant, audioCalls) = await startAudioAssistant();
      assistant.speakForTest = (gen, text, lang) {};
      assistant.flushListenerForTest = () async {};

      assistant.setMicMuted(true);
      await pumpEventQueue();

      final gen = assistant.generationForTest;
      assistant.sayForTest('Aviso importante.');
      // Speech starts while TTS is still synthesizing (before audio.play).
      assistant.handleHeardForTest(SpeechStarted());
      expect(assistant.speechPausedForTest, isTrue);

      assistant.handleSpeechForTest(Speech(gen, 'Aviso importante.', Float32List(150)));
      await pumpEventQueue();
      expect(audioCalls.where((c) => c == 'play'), isEmpty);

      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(silence * 2);
      expect(assistant.speechPausedForTest, isFalse);
      expect(audioCalls.where((c) => c == 'play'), hasLength(1));
    });

    test('never dispatches commands in micMuted even if an Utterance event arrives after flush', () async {
      final (assistant, _) = await startAudioAssistant();
      final asked = <String>[];
      assistant.askForTest = asked.add;
      assistant.flushListenerForTest = () async {};

      assistant.setMicMuted(true);
      await pumpEventQueue();

      assistant.handleHeardForTest(SpeechStarted());
      assistant.handleHeardForTest(utterance('apaga las luces'));
      assistant.handleHeardForTest(SpeechDropped());
      await pumpEventQueue();

      expect(asked, isEmpty);
      expect(assistant.lastHeard, isEmpty);
      expect(assistant.userSpeakingForTest, isFalse);
    });

    test('unmuting while paused resumes playback immediately and exits VAD-only mode', () async {
      final (assistant, audioCalls) = await startAudioAssistant();
      final vadModes = <bool>[];
      assistant.speakForTest = (gen, text, lang) {};
      assistant.setVadOnlyForTest = vadModes.add;
      assistant.flushListenerForTest = () async {};

      assistant.setMicMuted(true);
      await pumpEventQueue();

      final gen = assistant.generationForTest;
      assistant.sayForTest('Mensaje pausado.');
      assistant.handleSpeechForTest(Speech(gen, 'Mensaje pausado.', Float32List(200)));
      await pumpEventQueue();

      assistant.handleHeardForTest(SpeechStarted());
      await pumpEventQueue();
      expect(assistant.speechPausedForTest, isTrue);
      expect(audioCalls, contains('pause'));

      assistant.setMicMuted(false);
      await pumpEventQueue();
      expect(assistant.micMuted, isFalse);
      expect(assistant.speechPausedForTest, isFalse);
      expect(vadModes, [true, false]);
      expect(audioCalls, contains('resume'));
    });

    test('normal barge-in when micMuted is false still stops playback and accepts the user command', () async {
      final (assistant, audioCalls) = await startAudioAssistant();
      final asked = <String>[];
      assistant.speakForTest = (gen, text, lang) {};
      assistant.askForTest = asked.add;

      final gen = assistant.generationForTest;
      assistant.sayForTest('Respuesta larga.');
      assistant.handleSpeechForTest(Speech(gen, 'Respuesta larga.', Float32List(200)));
      await pumpEventQueue();
      expect(assistant.audio.isPlaying, isTrue);

      // Unmuted barge-in stops playback, increments generation, and listens to the command.
      assistant.handleHeardForTest(SpeechStarted());
      await pumpEventQueue();
      expect(assistant.speechPausedForTest, isFalse);
      expect(assistant.generationForTest, greaterThan(gen));
      expect(audioCalls, contains('stop'));
      expect(audioCalls, isNot(contains('pause')));

      assistant.handleHeardForTest(utterance('cambia el tema'));
      expect(asked, ['cambia el tema']);
    });

    test('wake-word mode when micMuted is false still uses normal speechSilence (unchanged)', () async {
      final (assistant, _) = await startAudioAssistant();
      final spoken = <String>[];
      assistant.wakeMode = WakeMode.on;
      assistant.speakForTest = (gen, text, lang) => spoken.add(text);

      assistant.handleHeardForTest(SpeechStarted());
      assistant.sayForTest('Respuesta normal.');
      expect(spoken, isEmpty);
      expect(assistant.speechHoldingForTest, isTrue);

      assistant.handleHeardForTest(SpeechDropped());
      // Should release after normalSilence (well before mutedSpeechSilence).
      await Future<void>.delayed(normalSilence * 2);
      expect(spoken, ['Respuesta normal.']);
    });

    test('pre-check holds reply in unmuted mode when VAD already detected speech before speaking', () async {
      final (assistant, audioCalls) = await startAudioAssistant();
      final spoken = <String>[];
      assistant.speakForTest = (gen, text, lang) => spoken.add(text);

      // Somebody is already speaking (VAD SpeechStarted) before Minerva starts her reply.
      assistant.handleHeardForTest(SpeechStarted());
      expect(assistant.userSpeakingForTest, isTrue);

      assistant.sayForTest('Hola, tengo una noticia.');
      expect(spoken, isEmpty, reason: 'must not start TTS over active VAD speech');
      expect(assistant.speechHoldingForTest, isTrue);
      expect(audioCalls.where((c) => c == 'play'), isEmpty);

      // Once room speech drops and backoff elapses, Minerva speaks cleanly.
      assistant.handleHeardForTest(SpeechDropped());
      await Future<void>.delayed(silence * 2);
      expect(assistant.speechHoldingForTest, isFalse);
      expect(spoken, ['Hola, tengo una noticia.']);
    });

    test('pre-check before TTS playback holds audio when live incoming voice starts mid-synthesis', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final audioCalls = <String>[];
      messenger.setMockMethodCallHandler(audioChannel, (call) async {
        audioCalls.add(call.method);
        if (call.method == 'start') return 'in=16000Hz play=1000Hz';
        return null;
      });
      messenger.setMockStreamHandler(
        audioEvents,
        MockStreamHandler.inline(onListen: (args, events) {}, onCancel: (args) {}),
      );
      messenger.setMockMethodCallHandler(windowChannel, (call) async => null);

      final assistant = Assistant(
        models: ModelStore(),
        speechSilence: normalSilence,
        mutedSpeechSilence: silence,
        incomingVoiceEndSilence: const Duration(milliseconds: 50),
      );
      addTearDown(() async {
        await assistant.audio.shutdown();
        assistant.dispose();
      });
      await assistant.audio.start(playRate: 1000);
      assistant.speakForTest = (gen, text, lang) {};
      final gen = assistant.generationForTest;

      // TTS synthesis starts while quiet, then live incoming voice arrives before Silero VAD fires.
      assistant.sayForTest('Aviso antes de hablar.');
      final loud = Float32List(512)..fillRange(0, 512, 0.14);
      assistant.handleMicForTest(loud);
      assistant.handleMicForTest(loud);
      assistant.handleMicForTest(loud);
      expect(assistant.incomingVoiceActiveForTest, isTrue);

      // TTS audio chunk arrives right now: pre-check pauses & buffers instead of calling audio.play.
      assistant.handleSpeechForTest(Speech(gen, 'Aviso antes de hablar.', Float32List(200)));
      await pumpEventQueue();
      expect(audioCalls.where((c) => c == 'play'), isEmpty);
      expect(assistant.speechPausedForTest, isTrue);

      // Incoming voice stops (50 ms) + backoff (120 ms) -> plays buffered TTS cleanly.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(assistant.speechPausedForTest, isFalse);
      expect(audioCalls.where((c) => c == 'play'), hasLength(1));
    });

    test('pre-check detects live incoming mic voice before Silero VAD onset and waits before speaking', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final audioCalls = <String>[];
      messenger.setMockMethodCallHandler(audioChannel, (call) async {
        audioCalls.add(call.method);
        if (call.method == 'start') return 'in=16000Hz play=1000Hz';
        return null;
      });
      messenger.setMockStreamHandler(
        audioEvents,
        MockStreamHandler.inline(onListen: (args, events) {}, onCancel: (args) {}),
      );
      messenger.setMockMethodCallHandler(windowChannel, (call) async => null);

      final assistant = Assistant(
        models: ModelStore(),
        speechSilence: normalSilence,
        mutedSpeechSilence: silence,
        incomingVoiceEndSilence: const Duration(milliseconds: 50),
      );
      addTearDown(() async {
        await assistant.audio.shutdown();
        assistant.dispose();
      });
      await assistant.audio.start(playRate: 1000);
      final spoken = <String>[];
      assistant.speakForTest = (gen, text, lang) => spoken.add(text);

      // Feed 3 frames of 512 samples (96 ms) with clear incoming speech energy (no SpeechStarted yet).
      final loud = Float32List(512)..fillRange(0, 512, 0.14);
      assistant.handleMicForTest(loud);
      assistant.handleMicForTest(loud);
      assistant.handleMicForTest(loud);
      expect(assistant.incomingVoiceActiveForTest, isTrue);
      expect(assistant.userSpeakingForTest, isFalse);

      // Reply becomes ready: pre-check holds it instead of starting TTS over the incoming voice.
      assistant.sayForTest('Te cuento luego.');
      expect(spoken, isEmpty);
      expect(assistant.speechHoldingForTest, isTrue);
      expect(audioCalls.where((c) => c == 'play'), isEmpty);

      // Incoming voice stops (50 ms end silence) + backoff (120 ms) -> finally speaks cleanly.
      await Future<void>.delayed(const Duration(milliseconds: 240));
      expect(assistant.incomingVoiceActiveForTest, isFalse);
      expect(spoken, ['Te cuento luego.']);
    });

    test('retry backoff samples fresh random values in [3 s, 6 s] when no fixed override is given', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(audioChannel, (call) async {
        if (call.method == 'start') return 'in=16000Hz play=1000Hz';
        return null;
      });
      messenger.setMockStreamHandler(
        audioEvents,
        MockStreamHandler.inline(onListen: (args, events) {}, onCancel: (args) {}),
      );
      messenger.setMockMethodCallHandler(windowChannel, (call) async => null);

      final a = Assistant(models: ModelStore(), retryRandom: math.Random(11));
      final b = Assistant(models: ModelStore(), retryRandom: math.Random(99));
      addTearDown(() {
        a.dispose();
        b.dispose();
      });
      a.flushListenerForTest = () async {};
      b.flushListenerForTest = () async {};
      a.setMicMuted(true);
      b.setMicMuted(true);
      await pumpEventQueue();

      a.handleHeardForTest(SpeechStarted());
      a.handleHeardForTest(SpeechDropped());
      b.handleHeardForTest(SpeechStarted());
      b.handleHeardForTest(SpeechDropped());

      final delayA = a.activeRetryDelayForTest!;
      final delayB = b.activeRetryDelayForTest!;
      expect(delayA.inMilliseconds, inInclusiveRange(3000, 6000));
      expect(delayB.inMilliseconds, inInclusiveRange(3000, 6000));
      expect(delayA, isNot(delayB), reason: 'independent Minervas must pick different backoff delays');
    });
  });
}
