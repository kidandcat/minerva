import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/speaker.dart';
import 'package:minerva/voice/speech_tracker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SpeechTracker', () {
    test('interruption right at the start preserves full first sentence and remaining queues as unsaid', () {
      var now = DateTime(2026, 12, 14, 22, 0, 0);
      final tracker = SpeechTracker(now: () => now);

      tracker.onQueuedForTts('El worker terminó la auditoría.');
      tracker.onQueuedForTts('Encontró tres fallos y abrió un PR.');
      tracker.onPlayed('El worker terminó la auditoría.', const Duration(seconds: 2));

      // Interrupted after only 100 ms (5% < 12% minSpokenFraction): treat entire sentence as unsaid.
      now = now.add(const Duration(milliseconds: 100));
      final snap = tracker.captureInterruption(
        heldSentences: const ['Todo listo para revisar.'],
        partialSentence: 'Avísame si quieres',
      );

      expect(snap, isNotNull);
      expect(snap!.said, isEmpty);
      expect(
        snap.unsaid,
        'El worker terminó la auditoría. Encontró tres fallos y abrió un PR. '
        'Todo listo para revisar. Avísame si quieres',
      );

      final note = tracker.takeContextNote();
      expect(
        note,
        '[interrupted before speaking; unsaid: "El worker terminó la auditoría. '
        'Encontró tres fallos y abrió un PR. Todo listo para revisar. Avísame si quieres"]',
      );
      // Consumed once: never repeats on subsequent turns.
      expect(tracker.pending, isNull);
      expect(tracker.takeContextNote(), isNull);
    });

    test('interruption mid-way across multiple sentences splits said vs unsaid accurately', () {
      var now = DateTime(2026, 12, 14, 22, 0, 0);
      final tracker = SpeechTracker(now: () => now);

      tracker.onQueuedForTts('Primera frase completa.');
      tracker.onQueuedForTts('uno dos tres cuatro cinco seis');
      tracker.onQueuedForTts('Tercera frase en cola.');
      tracker.onQueuedForTts('Cuarta frase aún sintetizando.');

      tracker.onPlayed('Primera frase completa.', const Duration(seconds: 1));
      tracker.onPlayed('uno dos tres cuatro cinco seis', const Duration(seconds: 2));
      tracker.onPlayed('Tercera frase en cola.', const Duration(seconds: 2));

      // At t = 2.0 s: sentence 1 finished (0..1s), sentence 2 is 50% through (1..3s),
      // sentence 3 has not started (3..5s), sentence 4 is still synthesizing.
      now = now.add(const Duration(seconds: 2));
      final snap = tracker.captureInterruption();

      expect(snap, isNotNull);
      expect(snap!.said, 'Primera frase completa. uno dos tres');
      expect(snap.unsaid, 'cuatro cinco seis Tercera frase en cola. Cuarta frase aún sintetizando.');

      final note = tracker.takeContextNote();
      expect(
        note,
        '[interrupted while speaking after "Primera frase completa. uno dos tres"; '
        'unsaid: "cuatro cinco seis Tercera frase en cola. Cuarta frase aún sintetizando."]',
      );
      expect(tracker.takeContextNote(), isNull);
    });

    test('normal completion (onIdle) or cut after >= 90% leaves no pending unsaid note', () {
      var now = DateTime(2026, 12, 14, 22, 0, 0);
      final tracker = SpeechTracker(now: () => now);

      tracker.onQueuedForTts('Todo completado.');
      tracker.onPlayed('Todo completado.', const Duration(seconds: 2));
      now = now.add(const Duration(seconds: 2));
      tracker.onIdle();

      expect(tracker.hasActiveSpeech, isFalse);
      expect(tracker.pending, isNull);
      expect(tracker.takeContextNote(), isNull);

      // Cut at 95% of a single sentence (>= maxUnsaidFraction 90%): treated as fully heard.
      tracker.onQueuedForTts('Casi al final.');
      tracker.onPlayed('Casi al final.', const Duration(seconds: 2));
      now = now.add(const Duration(milliseconds: 1900));
      expect(tracker.captureInterruption(), isNull);
      expect(tracker.pending, isNull);
      expect(tracker.takeContextNote(), isNull);
    });

    test('pause and resume shift playback timeline so paused time is not counted as spoken', () {
      var now = DateTime(2026, 12, 14, 22, 0, 0);
      final tracker = SpeechTracker(now: () => now);

      tracker.onQueuedForTts('uno dos tres cuatro');
      tracker.onPlayed('uno dos tres cuatro', const Duration(seconds: 2));

      // Pause after 0.5 s (25% played), stay paused for 4 s, then resume and interrupt right away.
      now = now.add(const Duration(milliseconds: 500));
      tracker.onPaused();
      now = now.add(const Duration(seconds: 4));
      tracker.onResumed();

      final snap = tracker.captureInterruption();
      expect(snap, isNotNull);
      expect(snap!.said, 'uno');
      expect(snap.unsaid, 'dos tres cuatro');
    });

    test('pending interruption note expires after ttl so stale context is never injected later', () {
      var now = DateTime(2026, 12, 14, 22, 0, 0);
      final tracker = SpeechTracker(now: () => now, ttl: const Duration(minutes: 2));

      tracker.onQueuedForTts('Algo que se cortó.');
      tracker.onPlayed('Algo que se cortó.', const Duration(seconds: 2));
      now = now.add(const Duration(milliseconds: 100));
      expect(tracker.captureInterruption(), isNotNull);

      now = now.add(const Duration(minutes: 2, seconds: 1));
      expect(tracker.pending, isNull);
      expect(tracker.takeContextNote(), isNull);
    });
  });

  group('Assistant barge-in said/unsaid integration', () {
    const audioChannel = MethodChannel('minerva/audio');
    const audioEvents = EventChannel('minerva/audio_events');
    const windowChannel = MethodChannel('minerva/window');

    tearDown(() {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(audioChannel, null);
      messenger.setMockStreamHandler(audioEvents, null);
      messenger.setMockMethodCallHandler(windowChannel, null);
    });

    Future<Assistant> startAssistant(DateTime Function() clock) async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(audioChannel, (call) async {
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
        clock: clock,
      );
      addTearDown(() async {
        await assistant.audio.shutdown();
        assistant.dispose();
      });
      await assistant.audio.start(playRate: 1000);
      return assistant;
    }

    test('captures unsaid worker report on early barge-in, delivers once on next user turn', () async {
      var now = DateTime(2026, 12, 14, 22, 10, 0);
      final assistant = await startAssistant(() => now);
      assistant.speakForTest = (_, _, _) {};
      final gen = assistant.generationForTest;

      assistant.sayForTest('El worker ha terminado.');
      assistant.sayForTest('Los 670 tests pasaron y el commit ya está hecho.');

      // First sentence starts playing (2000 samples @ 1000 Hz = 2 s); second still synthesizing.
      assistant.handleSpeechForTest(Speech(gen, 'El worker ha terminado.', Float32List(2000)));
      await pumpEventQueue();
      expect(assistant.audio.isPlaying, isTrue);

      // Jairo interrupts right after 100 ms (first word).
      now = now.add(const Duration(milliseconds: 100));
      assistant.handleHeardForTest(SpeechStarted());
      await pumpEventQueue();

      final pending = assistant.pendingInterruptedForTest;
      expect(pending, isNotNull);
      expect(pending!.said, isEmpty);
      expect(pending.unsaid, 'El worker ha terminado. Los 670 tests pasaron y el commit ya está hecho.');

      // Background notices/events must NOT consume the pending note.
      expect(assistant.formatInterruptedPrefix(isUserTurn: false), isEmpty);
      expect(assistant.pendingInterruptedForTest, isNotNull);

      // Next user turn receives the compact note and clears it permanently.
      final prefix = assistant.formatInterruptedPrefix(isUserTurn: true);
      expect(
        prefix,
        '[interrupted before speaking; unsaid: "El worker ha terminado. '
        'Los 670 tests pasaron y el commit ya está hecho."] ',
      );
      expect(assistant.pendingInterruptedForTest, isNull);
      expect(assistant.formatInterruptedPrefix(isUserTurn: true), isEmpty);
    });

    test('captures partial progress across multiple sentences on mid-reply barge-in', () async {
      var now = DateTime(2026, 12, 14, 22, 15, 0);
      final assistant = await startAssistant(() => now);
      assistant.speakForTest = (_, _, _) {};
      final gen = assistant.generationForTest;

      assistant.sayForTest('Primera frase lista.');
      assistant.sayForTest('uno dos tres cuatro');
      assistant.sayForTest('Tercera frase pendiente.');

      // Sentence 1: 1 s (1000 samples @ 1000 Hz); Sentence 2: 2 s (2000 samples @ 1000 Hz).
      assistant.handleSpeechForTest(Speech(gen, 'Primera frase lista.', Float32List(1000)));
      assistant.handleSpeechForTest(Speech(gen, 'uno dos tres cuatro', Float32List(2000)));
      await pumpEventQueue();

      // Barge-in at t = 2.0 s (halfway through sentence 2; sentence 3 still synthesizing).
      now = now.add(const Duration(seconds: 2));
      assistant.handleHeardForTest(SpeechStarted());
      await pumpEventQueue();

      final prefix = assistant.formatInterruptedPrefix(isUserTurn: true);
      expect(
        prefix,
        '[interrupted while speaking after "Primera frase lista. uno dos"; '
        'unsaid: "tres cuatro Tercera frase pendiente."] ',
      );
      expect(assistant.pendingInterruptedForTest, isNull);
    });

    test('normal finish without interruption leaves no interrupted context note', () async {
      var now = DateTime(2026, 12, 14, 22, 20, 0);
      final assistant = await startAssistant(() => now);
      assistant.speakForTest = (_, _, _) {};
      final gen = assistant.generationForTest;

      assistant.sayForTest('Todo listo.');
      assistant.handleSpeechForTest(Speech(gen, 'Todo listo.', Float32List(1000)));
      await pumpEventQueue();

      now = now.add(const Duration(seconds: 1));
      assistant.onAudioIdleForTest();

      expect(assistant.pendingInterruptedForTest, isNull);
      expect(assistant.formatInterruptedPrefix(isUserTurn: true), isEmpty);
    });
  });
}
