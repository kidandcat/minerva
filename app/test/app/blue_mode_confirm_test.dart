import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/voice/biometrics.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/speaker_id.dart';
import 'package:minerva/voice/voice_gate.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    languageSetting.value = null;
  });

  group('Assistant blue-mode confirmation', () {
    late Assistant a;

    setUp(() {
      a = Assistant(models: ModelStore());
    });

    tearDown(() {
      a.dispose();
    });

    test('does nothing when not in blue mode; cancel keeps blue mode intact', () async {
      var authCalls = 0;
      a.checkOwnerForTest = () async {
        authCalls++;
        return AuthResult.ok;
      };

      expect(a.foreignVoice, isFalse);
      expect(await a.confirmOwnerNow(), isFalse);
      expect(authCalls, 0);

      // Put Assistant in automatic blue mode with a recent foreign voice sighting.
      const stranger = VoiceIdentity(SpeakerKind.unknown, level: 0, score: 0.1, ownerScore: 0.1);
      final now = DateTime.now();
      a.voiceGateForTest.heard(stranger, now);
      a.debugSetForeign(true);
      expect(a.foreignVoice, isTrue);
      expect(a.presence.wake, isTrue);
      expect(a.voiceGateForTest.othersAround(now), isTrue);

      a.checkOwnerForTest = () async {
        authCalls++;
        return AuthResult.cancel;
      };
      expect(await a.confirmOwnerNow(), isFalse);
      expect(authCalls, 1);
      expect(a.foreignVoice, isTrue);
      expect(a.presence.wake, isTrue);
      expect(a.voiceGateForTest.othersAround(now), isTrue);
    });

    test('AuthResult.ok exits blue mode, restores owner level 3, clears othersAround and ignores concurrent taps',
        () async {
      const stranger = VoiceIdentity(SpeakerKind.unknown, level: 0, score: 0.1, ownerScore: 0.1);
      const unsure = VoiceIdentity(SpeakerKind.unsure, level: 0, score: 0.48, ownerScore: 0.48);
      final t0 = DateTime.now();
      a.voiceGateForTest.heard(stranger, t0);
      a.debugSetForeign(true);

      final gateCompleter = Completer<AuthResult>();
      var authCalls = 0;
      a.checkOwnerForTest = () {
        authCalls++;
        return gateCompleter.future;
      };

      final first = a.confirmOwnerNow();
      await pumpEventQueue();
      expect(a.activity, isNotEmpty);

      // Second tap while already confirming is ignored.
      final second = a.confirmOwnerNow();
      expect(await second, isFalse);
      expect(authCalls, 1);

      gateCompleter.complete(AuthResult.ok);
      expect(await first, isTrue);

      final t1 = DateTime.now();
      expect(a.activity, isEmpty);
      expect(a.foreignVoice, isFalse);
      expect(a.presence.wake, isFalse);
      expect(a.wakeActive, isFalse);
      expect(a.turnLevelForTest, 3);
      expect(a.voiceGateForTest.othersAround(t1), isFalse);
      expect(a.voiceGateForTest.trusted(t1), isTrue);
      expect(a.voiceGateForTest.check(unsure, t1), const GateDecision(GateVerdict.take, 3));
    });

    test('WakeMode.on keeps wakeActive blue but foreignVoice stays false', () async {
      a.debugSetForeign(true);
      expect(a.foreignVoice, isTrue);
      a.wakeMode = WakeMode.on;
      expect(a.wakeActive, isTrue);
      expect(a.foreignVoice, isFalse);
      expect(await a.confirmOwnerNow(), isFalse);
    });
  });

  group('RemoteAssistant & PhoneHost blue-mode sync', () {
    test('tracks state.foreign separately from manual wake, sends confirm_owner, and resets on peer down', () {
      final r = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
      addTearDown(r.dispose);
      final sent = <Map<String, Object?>>[];
      r.onSendForTest = sent.add;

      // Before host hello: confirmOwner sends nothing.
      r.handleMessage({'t': 'state', 'mode': 'listening', 'wake': true, 'foreign': true});
      r.confirmOwner();
      expect(sent, isEmpty);

      // Host ready + blue mode active.
      r.handleMessage({'t': 'hello'});
      expect(r.foreignVoice, isTrue);
      expect(r.presence.wake, isTrue);

      r.confirmOwner();
      expect(sent, [
        {'t': 'confirm_owner'},
      ]);

      // Manual wake mode (wake: true, foreign: false) keeps orb blue without showing unlock button.
      sent.clear();
      r.handleMessage({'t': 'state', 'mode': 'listening', 'wake': true, 'foreign': false});
      expect(r.presence.wake, isTrue);
      expect(r.wakeActive, isTrue);
      expect(r.foreignVoice, isFalse);
      r.confirmOwner();
      expect(sent, isEmpty);

      // Host confirms owner and clears blue mode.
      r.handleMessage({'t': 'state', 'mode': 'listening', 'wake': false, 'foreign': false});
      expect(r.presence.wake, isFalse);
      expect(r.foreignVoice, isFalse);

      // Disconnecting resets both wakeActive and foreignVoice.
      r.handleMessage({'t': 'state', 'mode': 'listening', 'wake': true, 'foreign': true});
      expect(r.foreignVoice, isTrue);
      r.handleMessage({'t': 'peer', 'up': false});
      expect(r.foreignVoice, isFalse);
      expect(r.wakeActive, isFalse);
      expect(r.presence.wake, isFalse);
    });

    test('PhoneHost invokes onConfirmOwner only while active', () async {
      final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 43, playRate: 24000, log: DisplayLog());
      addTearDown(host.close);
      var count = 0;
      host.onConfirmOwner = () => count++;

      // Not active yet -> ignored.
      host.handleMessage({'t': 'confirm_owner'});
      expect(count, 0);

      // Phone joined -> active -> invokes callback.
      host.handleMessage({'t': 'hello', 'w': 360, 'h': 740, 'platform': 'android'});
      expect(host.active, isTrue);
      host.handleMessage({'t': 'confirm_owner'});
      expect(count, 1);

      // Phone left -> ignored again.
      host.handleMessage({'t': 'peer', 'up': false});
      expect(host.active, isFalse);
      host.handleMessage({'t': 'confirm_owner'});
      expect(count, 1);
    });
  });
}
