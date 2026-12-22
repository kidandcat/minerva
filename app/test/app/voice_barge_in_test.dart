import 'dart:async';
import 'dart:io';
import 'dart:math' show sqrt;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/voice/biometrics.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/speaker.dart';
import 'package:minerva/voice/speaker_id.dart';
import 'package:minerva/voice/voice_profile.dart';
import 'package:minerva/voice/voice_speakers.dart';

Float32List _vec(Map<int, double> parts) {
  final v = Float32List(192);
  parts.forEach((i, w) => v[i] = w);
  return v;
}

Float32List _near(int a, double score, int b) => _vec({a: score, b: sqrt(1 - score * score)});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const audioChannel = MethodChannel('minerva/audio');
  const audioEvents = EventChannel('minerva/audio_events');
  const windowChannel = MethodChannel('minerva/window');

  late Directory tmp;
  late VoiceProfile owner;
  late VoiceSpeakers others;
  late DateTime now;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-voice-barge-in-test');
    owner = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
    others = VoiceSpeakers('${tmp.path}/voice_speakers.json', model: 'm');
    for (var i = 0; i < VoiceProfile.enrollSamples; i++) {
      owner.hear(_vec({0: 1}), 2.0);
    }
    expect(owner.ready, isTrue);
    now = DateTime(2026, 12, 22, 13, 0, 0);
  });

  tearDown(() async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(audioChannel, null);
    messenger.setMockStreamHandler(audioEvents, null);
    messenger.setMockMethodCallHandler(windowChannel, null);
    await others.saved;
    await owner.saved;
    tmp.deleteSync(recursive: true);
  });

  Future<({
    Assistant assistant,
    List<String> audioCalls,
    List<String> asked,
    List<String> spoken,
  })> startAssistant({
    VoiceProfile? profile,
    VoiceIdState voiceState = VoiceIdState.ready,
    WakeMode wakeMode = WakeMode.auto,
  }) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final audioCalls = <String>[];
    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      audioCalls.add(call.method);
      if (call.method == 'start') return 'in=16000Hz play=1000Hz';
      return null;
    });
    messenger.setMockStreamHandler(
      audioEvents,
      MockStreamHandler.inline(onListen: (_, _) {}, onCancel: (_) {}),
    );
    messenger.setMockMethodCallHandler(windowChannel, (_) async => null);

    final assistant = Assistant(
      models: ModelStore(),
      clock: () => now,
      mutedSpeechSilence: const Duration(milliseconds: 120),
    )..wakeMode = wakeMode;
    assistant.configureVoiceIdForTest(profile: profile ?? owner, speakers: others, state: voiceState);

    final asked = <String>[];
    final spoken = <String>[];
    assistant.askForTest = asked.add;
    assistant.speakForTest = (_, text, _) => spoken.add(text);

    addTearDown(() async {
      await assistant.audio.shutdown();
      assistant.dispose();
    });
    await assistant.audio.start(playRate: 1000);
    return (assistant: assistant, audioCalls: audioCalls, asked: asked, spoken: spoken);
  }

  Utterance utter(String text, {double seconds = 1.6, Float32List? voice}) =>
      Utterance(text, seconds, now, now, voice: voice);

  group('Assistant level-0 barge-in protection', () {
    test('unknown voice (level 0) does not stop playback, pause queued TTS, record unsaid, dispatch, or pollute speakers',
        () async {
      final h = await startAssistant();
      final gen = h.assistant.generationForTest;

      h.assistant.sayForTest('Primera frase importante.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Primera frase importante.', Float32List(2000)));
      await pumpEventQueue();
      expect(h.assistant.audio.isPlaying, isTrue);

      // Unknown voice begins talking over Minerva.
      h.assistant.handleHeardForTest(SpeechStarted());
      expect(h.assistant.bargeInDeferredForTest, isTrue);
      expect(h.assistant.generationForTest, gen);
      expect(h.audioCalls, isNot(contains('stop')));

      // Mid-speech probe classifies unknown level 0 -> blocked & marked ignored.
      h.assistant.handleHeardForTest(SpeechVoice(_vec({1: 1}), 0.8));
      expect(h.assistant.ignoredSpeechActiveForTest, isTrue);
      expect(h.assistant.generationForTest, gen);
      expect(h.audioCalls, isNot(contains('stop')));

      // A second sentence arrives while level-0 voice is still active: must NOT be held or paused!
      h.assistant.sayForTest('Segunda frase seguida.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Segunda frase seguida.', Float32List(1000)));
      await pumpEventQueue();
      expect(h.spoken, ['Primera frase importante.', 'Segunda frase seguida.']);
      expect(h.assistant.speechHoldingForTest, isFalse);
      expect(h.assistant.speechPausedForTest, isFalse);
      expect(h.audioCalls.where((c) => c == 'play'), hasLength(2));

      // Utterance closes: ignored without touching VoiceSpeakers (allowLearn: false).
      h.assistant.handleHeardForTest(utter('oye qué tal por ahí', voice: _vec({1: 1})));
      await pumpEventQueue();

      expect(h.audioCalls, isNot(contains('stop')));
      expect(h.assistant.generationForTest, gen);
      expect(h.assistant.pendingInterruptedForTest, isNull);
      expect(h.asked, isEmpty);
      expect(others.all, isEmpty, reason: 'speech over TTS must not create speaker profiles');
      expect(h.assistant.ignoredSpeechActiveForTest, isFalse);
    });

    test('known level-0 voice does not stop playback or chime in auto or always-on wake mode', () async {
      final stranger = others.learn(_vec({2: 1}), now)!;
      others.setLevel(stranger, 0);

      for (final mode in [WakeMode.auto, WakeMode.on]) {
        final h = await startAssistant(wakeMode: mode);
        final gen = h.assistant.generationForTest;
        final cuesBefore = h.assistant.presence.cueSeq;

        h.assistant.sayForTest('Explicación larga.');
        h.assistant.handleSpeechForTest(Speech(gen, 'Explicación larga.', Float32List(2000)));
        await pumpEventQueue();

        h.assistant.handleHeardForTest(SpeechStarted());
        h.assistant.handleHeardForTest(SpeechVoice(_near(2, 0.9, 5), 0.9));
        h.assistant.handleHeardForTest(utter('Minerva cállate ya', voice: _near(2, 0.9, 5)));
        await pumpEventQueue();

        expect(h.assistant.generationForTest, gen, reason: 'mode=$mode');
        expect(h.audioCalls, isNot(contains('stop')), reason: 'mode=$mode');
        expect(h.assistant.presence.cueSeq, cuesBefore, reason: 'mode=$mode must not chime');
        expect(h.asked, isEmpty, reason: 'mode=$mode');
      }
    });

    test('short 0.75 s level-0 utterance after level-0 probe does not fall back to recent-owner level 3', () async {
      final h = await startAssistant();
      // Owner spoke recently (alone).
      h.assistant.voiceGateForTest.heard(
        const VoiceIdentity(SpeakerKind.owner, level: 3, score: 0.9, ownerScore: 0.9),
        now,
      );
      now = now.add(const Duration(seconds: 10));

      final gen = h.assistant.generationForTest;
      h.assistant.sayForTest('Sigo explicando esto.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Sigo explicando esto.', Float32List(2000)));
      await pumpEventQueue();

      h.assistant.handleHeardForTest(SpeechStarted());
      h.assistant.handleHeardForTest(SpeechVoice(_vec({3: 1}), 0.75));
      // Utterance is shorter than Listener.voiceMinSeconds (1.0 s), so voice is null.
      h.assistant.handleHeardForTest(utter('no gracias', seconds: 0.75, voice: null));
      await pumpEventQueue();

      expect(h.assistant.generationForTest, gen);
      expect(h.audioCalls, isNot(contains('stop')));
      expect(h.asked, isEmpty);
    });

    test('short < 1.0 s "Minerva" with voice == null while a level-0 voice is around does not stop or chime', () async {
      final h = await startAssistant(wakeMode: WakeMode.on);
      h.assistant.voiceGateForTest.heard(
        const VoiceIdentity(SpeakerKind.unknown, level: 0, score: 0.1, ownerScore: 0.1),
        now,
      );
      now = now.add(const Duration(seconds: 5));

      final gen = h.assistant.generationForTest;
      final cuesBefore = h.assistant.presence.cueSeq;
      h.assistant.sayForTest('Estoy respondiendo.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Estoy respondiendo.', Float32List(2000)));
      await pumpEventQueue();

      h.assistant.handleHeardForTest(SpeechStarted());
      h.assistant.handleHeardForTest(utter('Minerva', seconds: 0.65, voice: null));
      await pumpEventQueue();

      expect(h.assistant.generationForTest, gen);
      expect(h.audioCalls, isNot(contains('stop')));
      expect(h.assistant.presence.cueSeq, cuesBefore);
      expect(h.asked, isEmpty);
    });

    test('authorized owner (level 3) interrupts smoothly on SpeechVoice and dispatches command', () async {
      final h = await startAssistant();
      final gen = h.assistant.generationForTest;
      final ownerSamplesBefore = owner.samples;

      h.assistant.sayForTest('El worker ha terminado.');
      h.assistant.sayForTest('Encontró dos mejoras importantes.');
      h.assistant.handleSpeechForTest(Speech(gen, 'El worker ha terminado.', Float32List(2000)));
      await pumpEventQueue();

      // Advance 100 ms so SpeechTracker treats the first sentence as mostly unsaid.
      now = now.add(const Duration(milliseconds: 100));
      h.assistant.handleHeardForTest(SpeechStarted());
      expect(h.assistant.generationForTest, gen, reason: 'deferred until probe verifies owner');

      h.assistant.handleHeardForTest(SpeechVoice(_near(0, 0.54, 4), 0.75));
      await pumpEventQueue();

      expect(h.audioCalls, contains('stop'));
      expect(h.assistant.generationForTest, greaterThan(gen));
      expect(h.assistant.pendingInterruptedForTest, isNotNull);
      expect(owner.samples, ownerSamplesBefore, reason: 'probe never mutates owner profile');

      h.assistant.handleHeardForTest(utter('resume en una frase', voice: _near(0, 0.85, 4)));
      await pumpEventQueue();
      expect(h.asked, ['resume en una frase']);
    });

    test('authorized known speaker (level 1 and level 2) interrupts smoothly on SpeechVoice', () async {
      for (final level in [1, 2]) {
        final guest = others.learn(_vec({4 + level: 1}), now)!;
        others.rename(guest, 'Invitado$level');
        others.setLevel(guest, level);

        final h = await startAssistant();
        final gen = h.assistant.generationForTest;
        h.assistant.sayForTest('Leyendo un resumen largo.');
        h.assistant.handleSpeechForTest(Speech(gen, 'Leyendo un resumen largo.', Float32List(2000)));
        await pumpEventQueue();

        h.assistant.handleHeardForTest(SpeechStarted());
        h.assistant.handleHeardForTest(SpeechVoice(_near(4 + level, 0.54, 9), 0.75));
        await pumpEventQueue();

        expect(h.audioCalls, contains('stop'), reason: 'level=$level');
        expect(h.assistant.generationForTest, greaterThan(gen), reason: 'level=$level');

        // In WakeMode.auto, another voice enables wake word mode, so address Minerva explicitly.
        h.assistant.handleHeardForTest(utter('Minerva para un segundo', voice: _near(4 + level, 0.9, 9)));
        await pumpEventQueue();
        expect(h.asked, ['para un segundo'], reason: 'level=$level');
      }
    });

    test('short owner barge-in (< 0.55 s, no probe) when owner is alone and recent interrupts on Utterance', () async {
      final h = await startAssistant();
      h.assistant.voiceGateForTest.heard(
        const VoiceIdentity(SpeakerKind.owner, level: 3, score: 0.92, ownerScore: 0.92),
        now,
      );
      now = now.add(const Duration(seconds: 15));

      final gen = h.assistant.generationForTest;
      h.assistant.sayForTest('Te sigo contando detalles.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Te sigo contando detalles.', Float32List(2000)));
      await pumpEventQueue();

      h.assistant.handleHeardForTest(SpeechStarted());
      expect(h.audioCalls, isNot(contains('stop')));
      h.assistant.handleHeardForTest(utter('para', seconds: 0.45, voice: null));
      await pumpEventQueue();

      expect(h.audioCalls, contains('stop'));
      expect(h.assistant.generationForTest, greaterThan(gen));
      expect(h.asked, ['para']);
    });

    test('borderline unsure SpeechVoice blocks when untrusted or others around, allows when trusted and alone',
        () async {
      // Untrusted: does not stop playback on probe; asks to confirm on Utterance without cutting speech.
      final h1 = await startAssistant();
      final authCompleter = Completer<AuthResult>();
      h1.assistant.checkOwnerForTest = () => authCompleter.future;
      final gen1 = h1.assistant.generationForTest;
      h1.assistant.sayForTest('Hablando sin parar.');
      h1.assistant.handleSpeechForTest(Speech(gen1, 'Hablando sin parar.', Float32List(2000)));
      await pumpEventQueue();

      h1.assistant.handleHeardForTest(SpeechStarted());
      h1.assistant.handleHeardForTest(SpeechVoice(_near(0, 0.44, 7), 0.8));
      expect(h1.audioCalls, isNot(contains('stop')));
      expect(h1.assistant.generationForTest, gen1);

      h1.assistant.handleHeardForTest(utter('cambia el tema', voice: _near(0, 0.44, 7)));
      await pumpEventQueue();
      expect(h1.audioCalls, isNot(contains('stop')), reason: 'keeps speaking while waiting for confirmation');
      authCompleter.complete(AuthResult.cancel);
      await pumpEventQueue();
      expect(h1.asked, isEmpty);

      // Trusted & others around: still does NOT interrupt.
      final h2 = await startAssistant();
      h2.assistant.voiceGateForTest.confirmed(const [], now);
      h2.assistant.voiceGateForTest.heard(
        const VoiceIdentity(SpeakerKind.unknown, level: 0, score: 0.1, ownerScore: 0.1),
        now,
      );
      final gen2 = h2.assistant.generationForTest;
      h2.assistant.sayForTest('Hay gente alrededor.');
      h2.assistant.handleSpeechForTest(Speech(gen2, 'Hay gente alrededor.', Float32List(2000)));
      await pumpEventQueue();

      h2.assistant.handleHeardForTest(SpeechStarted());
      h2.assistant.handleHeardForTest(SpeechVoice(_near(0, 0.44, 7), 0.8));
      expect(h2.audioCalls, isNot(contains('stop')));
      expect(h2.assistant.generationForTest, gen2);

      // Trusted & alone: interrupts cleanly.
      final h3 = await startAssistant();
      h3.assistant.voiceGateForTest.confirmed(const [], now);
      final gen3 = h3.assistant.generationForTest;
      h3.assistant.sayForTest('Solo con el dueño.');
      h3.assistant.handleSpeechForTest(Speech(gen3, 'Solo con el dueño.', Float32List(2000)));
      await pumpEventQueue();

      h3.assistant.handleHeardForTest(SpeechStarted());
      h3.assistant.handleHeardForTest(SpeechVoice(_near(0, 0.44, 7), 0.8));
      await pumpEventQueue();
      expect(h3.audioCalls, contains('stop'));
      expect(h3.assistant.generationForTest, greaterThan(gen3));
    });

    test('unenrolled voice profile (enrolling) preserves immediate barge-in on SpeechStarted', () async {
      final unenrolled = VoiceProfile('${tmp.path}/unenrolled.json', model: 'm');
      final h = await startAssistant(profile: unenrolled, voiceState: VoiceIdState.enrolling);

      final gen = h.assistant.generationForTest;
      h.assistant.sayForTest('Perfil aún no entrenado.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Perfil aún no entrenado.', Float32List(2000)));
      await pumpEventQueue();

      h.assistant.handleHeardForTest(SpeechStarted());
      await pumpEventQueue();
      expect(h.assistant.bargeInDeferredForTest, isFalse);
      expect(h.audioCalls, contains('stop'));
      expect(h.assistant.generationForTest, greaterThan(gen));
    });

    test('background level-0 speech followed by owner talking over it interrupts on the later probe', () async {
      final h = await startAssistant();
      final gen = h.assistant.generationForTest;

      h.assistant.sayForTest('Explicación extensa en marcha.');
      h.assistant.handleSpeechForTest(Speech(gen, 'Explicación extensa en marcha.', Float32List(4000)));
      await pumpEventQueue();

      // Background level-0 voice starts first and is blocked.
      h.assistant.handleHeardForTest(SpeechStarted());
      h.assistant.handleHeardForTest(SpeechVoice(_vec({8: 1}), 0.65));
      expect(h.assistant.ignoredSpeechActiveForTest, isTrue);
      expect(h.audioCalls, isNot(contains('stop')));
      expect(h.assistant.generationForTest, gen);

      // Owner talks over the same VAD segment: subsequent sliding-window probe verifies owner.
      h.assistant.handleHeardForTest(SpeechVoice(_near(0, 0.78, 8), 1.3));
      await pumpEventQueue();
      expect(h.assistant.ignoredSpeechActiveForTest, isFalse);
      expect(h.audioCalls, contains('stop'));
      expect(h.assistant.generationForTest, greaterThan(gen));

      h.assistant.handleHeardForTest(utter('oye espera', voice: _near(0, 0.85, 8)));
      await pumpEventQueue();
      expect(h.asked, ['oye espera']);
    });
  });
}
