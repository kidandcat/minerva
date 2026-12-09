import 'dart:typed_data';

import 'dart:async';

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
    var notifications = 0;
    assistant.addListener(() => notifications++);

    expect(assistant.micMuted, isFalse);
    expect(assistant.muted, isFalse);

    assistant.toggleMicMute();
    await pumpEventQueue();
    expect(assistant.micMuted, isTrue);
    expect(assistant.presence.micMuted, isTrue);
    expect(assistant.audio.micMuted, isTrue);
    expect(assistant.muted, isFalse, reason: 'mic mute must never trigger output [muted] mode');
    expect(assistant.presence.muted, isFalse);
    expect(
      Telegram.turnTag(telegram: false, muted: assistant.muted, reachable: true, phone: '', mutedNote: '[muted]'),
      '',
    );
    expect(audioCalls, [('setMicMuted', true)]);
    expect(windowCalls, [('setMicMuted', true)]);
    expect(notifications, 1);

    // Calling setMicMuted(true) again is a no-op.
    assistant.setMicMuted(true);
    expect(notifications, 1);

    assistant.toggleMicMute();
    await pumpEventQueue();
    expect(assistant.micMuted, isFalse);
    expect(assistant.presence.micMuted, isFalse);
    expect(assistant.audio.micMuted, isFalse);
    expect(audioCalls.last, ('setMicMuted', false));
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
}
