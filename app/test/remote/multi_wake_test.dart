import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/phone_hosts.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_multi_view.dart';
import 'package:minerva/usage/usage_rings.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';

class _TestBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  @override
  bool isPlaying = false;
  @override
  bool isPaused = false;
  @override
  bool running = true;
  @override
  Stream<Float32List> get mic => _mic.stream;
  @override
  Stream<(Float32List, int)> get output => _out.stream;
  @override
  Stream<void> get idle => _idle.stream;
  @override
  Future<String> start({required int playRate}) async {
    running = true;
    return 'test';
  }

  @override
  Future<void> play(Float32List samples) async => isPlaying = true;
  @override
  Future<void> pause() async => isPaused = true;
  @override
  Future<void> resume() async => isPaused = false;
  @override
  Future<void> stop() async {
    final was = isPlaying;
    isPlaying = false;
    isPaused = false;
    if (was) _idle.add(null);
  }

  @override
  Future<void> shutdown() async {
    running = false;
    isPlaying = false;
    isPaused = false;
  }

  Future<void> close() async {
    await _mic.close();
    await _out.close();
    await _idle.close();
  }
}

RemoteHostSession _session(
  String id,
  String name,
  AudioFloor floor, {
  bool ready = true,
  bool micMuted = false,
  List<Map<String, Object?>>? sent,
}) {
  final cfg = PhoneHostConfig(id: id, name: name, relay: 'wss://minerva.kidandcat.com', key: id.padRight(43, 'k'));
  final a = RemoteAssistant(relay: cfg.relay, key: cfg.key, floor: floor, hostId: id, syncGlobalSettings: false);
  if (sent != null) a.onSendForTest = sent.add;
  if (ready) {
    a
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': micMuted, 'wake': false, 'foreign': false});
  }
  return RemoteHostSession(config: cfg, assistant: a);
}

Widget _wrap(Widget child, {Locale locale = const Locale('es')}) => MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData.dark(),
      home: Scaffold(body: child),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AudioFloor automatic multi-wake coordination', () {
    test('toggles onMultiWake across 0 ↔ 1 ↔ 2 ↔ 3 listening hosts and on unregister', () async {
      final backend = _TestBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      final logA = <bool>[];
      final logB = <bool>[];
      final logC = <bool>[];

      floor
        ..register('a', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {}, onMultiWake: logA.add)
        ..register('b', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {}, onMultiWake: logB.add)
        ..register('c', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {}, onMultiWake: logC.add);

      expect(floor.listeningCount, 0);
      expect(floor.multiWakeActive, isFalse);

      // 1 listening: stays off.
      floor.setListening('a', true);
      expect(floor.listeningCount, 1);
      expect(floor.multiWakeActive, isFalse);
      expect(logA, isEmpty);

      // 2 listening: both a and b turn on; muted c stays untouched.
      floor.setListening('b', true);
      expect(floor.listeningCount, 2);
      expect(floor.multiWakeActive, isTrue);
      expect(logA, [true]);
      expect(logB, [true]);
      expect(logC, isEmpty);

      // 3 listening: c turns on; a and b do not get duplicate events.
      floor.setListening('c', true);
      expect(floor.listeningCount, 3);
      expect(logA, [true]);
      expect(logB, [true]);
      expect(logC, [true]);

      // Mute c (3 -> 2): only c turns off; a and b remain on.
      floor.setListening('c', false);
      expect(floor.listeningCount, 2);
      expect(floor.multiWakeActive, isTrue);
      expect(logA, [true]);
      expect(logB, [true]);
      expect(logC, [true, false]);

      // Mute b (2 -> 1): both a and b turn off.
      floor.setListening('b', false);
      expect(floor.listeningCount, 1);
      expect(floor.multiWakeActive, isFalse);
      expect(logA, [true, false]);
      expect(logB, [true, false]);

      // Unmute b again (1 -> 2), then unregister b (2 -> 1).
      floor.setListening('b', true);
      expect(logA, [true, false, true]);
      expect(logB, [true, false, true]);

      floor.unregister('b');
      expect(floor.listeningCount, 1);
      expect(floor.multiWakeActive, isFalse);
      expect(logA, [true, false, true, false]);
    });
  });

  group('RemoteAssistant multi-host wake sync', () {
    test('enters and exits blue mode automatically on 1 ↔ 2 unmuted hosts and preserves user wakeMode', () async {
      final backend = _TestBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final sentA = <Map<String, Object?>>[];
      final sentB = <Map<String, Object?>>[];

      final sA = _session('a', 'Minerva', floor, ready: false, sent: sentA);
      final sB = _session('b', 'Atenea', floor, ready: false, sent: sentB);
      addTearDown(() async {
        sA.assistant.dispose();
        sB.assistant.dispose();
        floor.dispose();
        await backend.close();
      });

      // Only A connected and unmuted: no multi_wake.
      sA.assistant
        ..handleMessage({'t': 'hello', 'rate': 24000})
        ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false, 'foreign': false});
      expect(sA.assistant.wakeActive, isFalse);
      expect(sA.assistant.presence.wake, isFalse);
      expect(sA.assistant.foreignVoice, isFalse);
      expect(sentA, isEmpty);

      // B connects unmuted -> both enter blue mode immediately and send multi_wake{on: true}.
      sB.assistant
        ..handleMessage({'t': 'hello', 'rate': 24000})
        ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false, 'foreign': false});
      expect(sA.assistant.wakeActive, isTrue);
      expect(sA.assistant.presence.wake, isTrue);
      expect(sA.assistant.multiWake, isTrue);
      expect(sA.assistant.foreignVoice, isFalse);
      expect(sB.assistant.wakeActive, isTrue);
      expect(sB.assistant.presence.wake, isTrue);
      expect(sB.assistant.multiWake, isTrue);
      expect(sB.assistant.foreignVoice, isFalse);
      expect(sentA, [{'t': 'multi_wake', 'on': true}]);
      expect(sentB, [{'t': 'multi_wake', 'on': true}]);

      // Even after desktops echo state{wake: true, foreign: false}, foreignVoice stays false.
      sA.assistant.handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': true, 'foreign': false});
      sB.assistant.handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': true, 'foreign': false});
      expect(sA.assistant.foreignVoice, isFalse);
      expect(sB.assistant.foreignVoice, isFalse);

      // Mute B -> back to 1 unmuted -> A exits blue mode and sends multi_wake{on: false}.
      sentA.clear();
      sentB.clear();
      sB.assistant.toggleMicMute();
      expect(sB.assistant.micMuted, isTrue);
      expect(sA.assistant.multiWake, isFalse);
      expect(sA.assistant.wakeActive, isFalse);
      expect(sA.assistant.presence.wake, isFalse);
      expect(sentA, [{'t': 'multi_wake', 'on': false}]);
      expect(sentB, [
        {'t': 'mic_mute', 'on': true},
        {'t': 'multi_wake', 'on': false},
      ]);

      // Configure A's user setting to WakeMode.on ("Always"), then unmute & re-mute B.
      sA.assistant.handleMessage({'t': 'settings', 'wake_mode': 'on'});
      sA.assistant.handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': true, 'foreign': false});
      sentA.clear();
      sB.assistant.toggleMicMute(); // 1 -> 2
      expect(sA.assistant.multiWake, isTrue);
      expect(sB.assistant.multiWake, isTrue);

      sB.assistant.toggleMicMute(); // 2 -> 1
      expect(sA.assistant.multiWake, isFalse);
      expect(sA.assistant.wakeActive, isTrue, reason: 'WakeMode.on must remain active when returning to 1 host');
      expect(sA.assistant.presence.wake, isTrue);
      expect(sB.assistant.wakeActive, isFalse);

      // Reset A to WakeMode.off, unmute B (1 -> 2), then disconnect B -> A exits blue mode.
      sA.assistant.handleMessage({'t': 'settings', 'wake_mode': 'off'});
      sA.assistant.handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false, 'foreign': false});
      sB.assistant.toggleMicMute(); // 1 -> 2
      expect(sA.assistant.wakeActive, isTrue);
      sentA.clear();
      sB.assistant.handleMessage({'t': 'peer', 'up': false});
      expect(sA.assistant.multiWake, isFalse);
      expect(sA.assistant.wakeActive, isFalse);
      expect(sA.assistant.presence.wake, isFalse);
      expect(sentA, [{'t': 'multi_wake', 'on': false}]);
    });

    test('host output-muted (muted: true) does not count as an active mic for multi-wake', () async {
      final backend = _TestBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final sA = _session('a', 'Minerva', floor);
      final sB = _session('b', 'Atenea', floor);
      addTearDown(() async {
        sA.assistant.dispose();
        sB.assistant.dispose();
        floor.dispose();
        await backend.close();
      });

      expect(sA.assistant.wakeActive, isTrue);
      expect(sB.assistant.wakeActive, isTrue);

      // Mac B's volume is muted -> only A is listening -> A leaves blue mode.
      sB.assistant.handleMessage({'t': 'state', 'mode': 'idle', 'muted': true, 'mic_muted': false, 'wake': false});
      expect(sA.assistant.multiWake, isFalse);
      expect(sA.assistant.wakeActive, isFalse);
      expect(sA.assistant.presence.wake, isFalse);
    });
  });

  group('PhoneHost + Desktop Assistant wake-word enforcement', () {
    test('PhoneHost forwards multi_wake only while active and Assistant enforces wake word without changing wakeMode',
        () {
      final assistant = Assistant(models: ModelStore());
      final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 43, playRate: 24000, log: DisplayLog());
      addTearDown(() async {
        await host.close();
        assistant.dispose();
      });

      final asked = <String>[];
      assistant.askForTest = asked.add;
      assistant.wakeMode = WakeMode.off;
      host.onMultiWake = assistant.setPhoneMultiWake;
      host.onLeave = () => assistant.setPhoneMultiWake(false);

      // Ignored before phone hello.
      host.handleMessage({'t': 'multi_wake', 'on': true});
      expect(assistant.phoneMultiWake, isFalse);
      expect(assistant.wakeActive, isFalse);

      // Phone joins: without multi_wake, utterances without wake word are accepted.
      host.handleMessage({'t': 'hello', 'w': 360, 'h': 740, 'platform': 'android'});
      final t0 = DateTime.now();
      assistant.handleHeardForTest(Utterance('qué hora es', 1.0, t0, t0));
      expect(asked, ['qué hora es']);

      // Phone activates multi_wake -> blue mode on, wakeMode stays off, foreignVoice stays false.
      host.handleMessage({'t': 'multi_wake', 'on': true});
      expect(assistant.phoneMultiWake, isTrue);
      expect(assistant.wakeMode, WakeMode.off);
      expect(assistant.wakeActive, isTrue);
      expect(assistant.presence.wake, isTrue);
      expect(assistant.foreignVoice, isFalse);

      // Utterance without wake word is ignored.
      asked.clear();
      assistant.handleHeardForTest(Utterance('qué tiempo hace hoy', 1.2, t0, t0));
      expect(asked, isEmpty);

      // Utterance beginning with wake word is taken (with wake word stripped).
      assistant.handleHeardForTest(Utterance('Minerva, qué tiempo hace hoy', 1.4, t0, t0));
      expect(asked, ['qué tiempo hace hoy']);

      // Phone turns multi_wake off -> restored to WakeMode.off, utterances work without wake word again.
      asked.clear();
      host.handleMessage({'t': 'multi_wake', 'on': false});
      expect(assistant.phoneMultiWake, isFalse);
      expect(assistant.wakeMode, WakeMode.off);
      expect(assistant.wakeActive, isFalse);
      expect(assistant.presence.wake, isFalse);

      assistant.handleHeardForTest(Utterance('pon música', 0.9, t0, t0));
      expect(asked, ['pon música']);

      // If phone disconnects while multi_wake is on, desktop resets phoneMultiWake automatically.
      host.handleMessage({'t': 'multi_wake', 'on': true});
      expect(assistant.wakeActive, isTrue);
      host.handleMessage({'t': 'peer', 'up': false});
      expect(assistant.phoneMultiWake, isFalse);
      expect(assistant.wakeActive, isFalse);
      expect(assistant.presence.wake, isFalse);

      // Respects user WakeMode.on when multi_wake turns off.
      assistant.wakeMode = WakeMode.on;
      assistant.setPhoneMultiWake(true);
      assistant.setPhoneMultiWake(false);
      expect(assistant.wakeActive, isTrue);
    });
  });

  group('RemoteMultiView blue-mode visual transitions', () {
    testWidgets('shows blue orbs/mic icons with 2 unmuted Minervas and restores normal mode on 1 unmuted',
        (tester) async {
      tester.view.physicalSize = const Size(377, 702);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final backend = _TestBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final s1 = _session('casa', 'Minerva', floor);
      final s2 = _session('oficina', 'Atenea', floor);
      final sessions = [s1, s2];
      addTearDown(() async {
        s1.assistant.dispose();
        s2.assistant.dispose();
        floor.dispose();
        await backend.close();
      });

      void soloMic(String id) {
        for (final s in sessions) {
          if (!s.assistant.ready || s.config.id == id) continue;
          if (!s.assistant.micMuted) s.assistant.toggleMicMute();
        }
        for (final s in sessions) {
          if (!s.assistant.ready || s.config.id != id) continue;
          if (s.assistant.micMuted) s.assistant.toggleMicMute();
        }
      }

      await tester.pumpWidget(_wrap(RemoteMultiView(
        sessions: sessions,
        focusedDisplayHostId: null,
        onFocusDisplay: (_) {},
        onOpenHosts: () {},
        onSoloMic: soloMic,
      )));
      await tester.pump();

      Color? micIconColor(String id) {
        final icon = tester.widget<Icon>(
          find.descendant(of: find.byKey(RemoteMultiView.micButtonKey(id)), matching: find.byType(Icon)),
        );
        return icon.color;
      }

      // 2 unmuted: both are in blue mode (orb wake + light-blue mic icon), no "Soy yo" button.
      expect(s1.assistant.wakeActive, isTrue);
      expect(s1.assistant.presence.wake, isTrue);
      expect(s2.assistant.wakeActive, isTrue);
      expect(s2.assistant.presence.wake, isTrue);
      expect(micIconColor('casa'), const Color(0xFF7DD3FC));
      expect(micIconColor('oficina'), const Color(0xFF7DD3FC));
      expect(find.text('Soy yo'), findsNothing);

      // Tap Oficina's orb to mute it (2 -> 1 unmuted): Casa exits blue mode to green.
      await tester.tap(find.byKey(RemoteMultiView.orbKey('oficina')));
      await tester.pump();
      expect(s2.assistant.micMuted, isTrue);
      expect(s1.assistant.wakeActive, isFalse);
      expect(s1.assistant.presence.wake, isFalse);
      expect(micIconColor('casa'), paceGreen);

      // Tap Oficina's orb to unmute it (1 -> 2 unmuted): both re-enter blue mode.
      await tester.tap(find.byKey(RemoteMultiView.orbKey('oficina')));
      await tester.pump();
      expect(s2.assistant.micMuted, isFalse);
      expect(s1.assistant.wakeActive, isTrue);
      expect(s1.assistant.presence.wake, isTrue);
      expect(s2.assistant.wakeActive, isTrue);
      expect(s2.assistant.presence.wake, isTrue);
      expect(micIconColor('casa'), const Color(0xFF7DD3FC));
      expect(micIconColor('oficina'), const Color(0xFF7DD3FC));

      // Tap Solo on Casa (2 -> 1 unmuted): Oficina muted, Casa leaves blue mode to green.
      await tester.tap(find.byKey(RemoteMultiView.soloButtonKey('casa')));
      await tester.pump();
      expect(s1.assistant.micMuted, isFalse);
      expect(s2.assistant.micMuted, isTrue);
      expect(s1.assistant.wakeActive, isFalse);
      expect(s1.assistant.presence.wake, isFalse);
      expect(micIconColor('casa'), paceGreen);

      await tester.pumpWidget(const SizedBox());
    });
  });
}
