import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/speech_hold.dart';

void main() {
  group('waits', () {
    test('waits whenever somebody is already speaking (any mode) or during mic-muted cooldown', () {
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: true, speaking: false, telegram: false), isTrue);
      expect(SpeechHold.waits(wakeActive: false, userSpeaking: true, speaking: false, telegram: false), isTrue);
      expect(
        SpeechHold.waits(wakeActive: false, micMuted: true, userSpeaking: true, speaking: false, telegram: false),
        isTrue,
      );
      expect(
        SpeechHold.waits(wakeActive: false, micMuted: true, userSpeaking: false, speaking: false, telegram: false),
        isFalse,
      );
      expect(
        SpeechHold.waits(
          wakeActive: false,
          micMuted: true,
          userSpeaking: false,
          recentlySpoke: true,
          speaking: false,
          telegram: false,
        ),
        isTrue,
      );
      expect(
        SpeechHold.waits(
          wakeActive: true,
          micMuted: false,
          userSpeaking: false,
          recentlySpoke: true,
          speaking: false,
          telegram: false,
        ),
        isFalse,
      );
      expect(
        SpeechHold.waits(wakeActive: false, micMuted: true, userSpeaking: true, speaking: true, telegram: false),
        isFalse,
      );
      expect(
        SpeechHold.waits(wakeActive: false, micMuted: true, userSpeaking: true, speaking: false, telegram: true),
        isFalse,
      );
    });

    test('does not wait when nobody talks', () {
      expect(SpeechHold.waits(wakeActive: false, userSpeaking: false, speaking: false, telegram: false), isFalse);
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: false, speaking: false, telegram: false), isFalse);
    });

    test('not once she is speaking (barge-in stays), nor for a Telegram turn', () {
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: true, speaking: true, telegram: false), isFalse);
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: true, speaking: false, telegram: true), isFalse);
    });
  });

  group('defaults and CSMA/CD random backoff', () {
    test('uses 600 ms normal silence and random 3–6 s retry backoff by default', () {
      final hold = SpeechHold(release: (_) {}, random: math.Random(42));
      expect(hold.silence, const Duration(milliseconds: 600));
      expect(hold.mutedSilenceMin, const Duration(seconds: 3));
      expect(hold.mutedSilenceMax, const Duration(seconds: 6));
      expect(hold.fixedMutedSilence, isNull);

      final samples = {for (var i = 0; i < 40; i++) hold.nextMutedSilence()};
      for (final d in samples) {
        expect(d.inMilliseconds, greaterThanOrEqualTo(3000));
        expect(d.inMilliseconds, lessThanOrEqualTo(6000));
      }
      expect(samples.length, greaterThan(10), reason: 'backoff must vary randomly to desynchronize peer Minervas');
    });

    test('randomBackoff stays within [min, max] and degenerates cleanly when min >= max', () {
      expect(
        SpeechHold.randomBackoff(
          min: const Duration(milliseconds: 500),
          max: const Duration(milliseconds: 500),
        ),
        const Duration(milliseconds: 500),
      );

      final rng = math.Random(7);
      for (var i = 0; i < 100; i++) {
        final d = SpeechHold.randomBackoff(
          min: const Duration(seconds: 3),
          max: const Duration(seconds: 6),
          random: rng,
        );
        expect(d.inMilliseconds, inInclusiveRange(3000, 6000));
      }
    });

    test('userStopped(muted: true) uses randomized backoff range when no fixed override is set', () async {
      final released = <List<HeldSentence>>[];
      final hold = SpeechHold(
        release: released.add,
        silence: const Duration(milliseconds: 10),
        mutedSilenceMin: const Duration(milliseconds: 60),
        mutedSilenceMax: const Duration(milliseconds: 120),
        random: math.Random(1),
      );
      addTearDown(hold.clear);

      hold.add(1, 'Hola.', capped: false);
      hold.userStopped(muted: true);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(released, isEmpty, reason: 'must wait at least mutedSilenceMin');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(released, hasLength(1));
    });
  });

  group('hold', () {
    const silence = Duration(milliseconds: 40);
    const mutedSilence = Duration(milliseconds: 140);
    const cap = Duration(milliseconds: 400);
    late List<List<HeldSentence>> released;
    late SpeechHold hold;

    setUp(() {
      released = [];
      hold = SpeechHold(release: released.add, silence: silence, mutedSilence: mutedSilence, cap: cap);
    });

    tearDown(() => hold.clear());

    test('speaks the held sentences in order once the speech ended and the silence went by', () async {
      hold.add(3, 'Uno.');
      hold.add(3, 'Dos.', lang: 'es');
      expect(hold.holding, isTrue);
      await Future<void>.delayed(silence * 2);
      expect(released, isEmpty, reason: 'still talking');
      hold.userStopped();
      await Future<void>.delayed(silence ~/ 2);
      expect(released, isEmpty, reason: 'the silence is not over yet');
      await Future<void>.delayed(silence * 2);
      expect(released, hasLength(1));
      expect(released.single.map((s) => (s.generation, s.text, s.lang)), [(3, 'Uno.', null), (3, 'Dos.', 'es')]);
      expect(hold.holding, isFalse);
    });

    test('somebody starting again restarts the silence', () async {
      hold.add(1, 'Hola.');
      hold.userStopped();
      await Future<void>.delayed(silence ~/ 2);
      hold.userStarted();
      await Future<void>.delayed(silence * 2);
      expect(released, isEmpty);
      hold.userStopped();
      await Future<void>.delayed(silence * 2);
      expect(released, hasLength(1));
    });

    test('a sentence ready during the silence joins the others', () async {
      hold.add(1, 'Uno.');
      hold.userStopped();
      hold.add(1, 'Dos.');
      await Future<void>.delayed(silence * 2);
      expect(released.single.map((s) => s.text), ['Uno.', 'Dos.']);
    });

    test('does not wait longer than the cap while somebody keeps talking', () async {
      hold.add(1, 'Hola.');
      await Future<void>.delayed(cap ~/ 2);
      expect(released, isEmpty);
      await Future<void>.delayed(cap);
      expect(released, hasLength(1));
      expect(hold.holding, isFalse);
    });

    test('clear drops what is held and its timers', () async {
      hold.add(1, 'Hola.');
      hold.userStopped();
      hold.clear();
      expect(hold.holding, isFalse);
      await Future<void>.delayed(cap * 1.5);
      expect(released, isEmpty);
    });

    test('speech ending with nothing held does nothing', () async {
      hold.userStopped();
      await Future<void>.delayed(silence * 2);
      expect(released, isEmpty);
    });

    test('uncapped hold (mic muted) waits past cap until silence returns or flush is called', () async {
      hold.add(2, 'Espero.', capped: false);
      await Future<void>.delayed(cap * 1.5);
      expect(released, isEmpty, reason: 'uncapped hold must not interrupt ongoing speech');
      expect(hold.holding, isTrue);

      hold.userStopped(muted: true);
      // Must still be waiting past the normal wake-word silence window.
      await Future<void>.delayed(silence * 2);
      expect(released, isEmpty, reason: 'mic-muted hold must wait mutedSilence, not normal silence');
      await Future<void>.delayed(mutedSilence);
      expect(released, hasLength(1));
      expect(released.single.map((s) => s.text), ['Espero.']);

      // Explicit remaining wait overrides mutedSilence.
      released.clear();
      hold.add(2, 'Poco.', capped: false);
      hold.userStopped(wait: const Duration(milliseconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(released, hasLength(1));
      expect(released.single.map((s) => s.text), ['Poco.']);

      // flush() releases immediately without waiting for silence.
      released.clear();
      hold.add(3, 'Ahora.', capped: false);
      hold.flush();
      expect(released, hasLength(1));
      expect(released.single.map((s) => s.text), ['Ahora.']);
      expect(hold.holding, isFalse);
    });
  });
}
