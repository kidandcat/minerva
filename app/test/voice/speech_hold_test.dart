import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/speech_hold.dart';

void main() {
  group('waits', () {
    test('only with the wake word mode or mic muted, somebody talking and her voice not out yet', () {
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: true, speaking: false, telegram: false), isTrue);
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

    test('not without the wake word mode, nor when nobody talks', () {
      expect(SpeechHold.waits(wakeActive: false, userSpeaking: true, speaking: false, telegram: false), isFalse);
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: false, speaking: false, telegram: false), isFalse);
    });

    test('not once she is speaking (barge-in stays), nor for a Telegram turn', () {
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: true, speaking: true, telegram: false), isFalse);
      expect(SpeechHold.waits(wakeActive: true, userSpeaking: true, speaking: false, telegram: true), isFalse);
    });
  });

  group('defaults', () {
    test('uses 600 ms for normal wake-word silence and 1800 ms for mic-muted silence', () {
      final hold = SpeechHold(release: (_) {});
      expect(hold.silence, const Duration(milliseconds: 600));
      expect(hold.mutedSilence, const Duration(milliseconds: 1800));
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
