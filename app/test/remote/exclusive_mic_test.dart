import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/phone_hosts.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_multi_view.dart';

class _TestAudioBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  final _interruptions = StreamController<(bool, bool)>.broadcast();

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
  bool interrupted = false;
  @override
  Stream<void> get idle => _idle.stream;
  @override
  Stream<(bool, bool)> get interruptions => _interruptions.stream;

  @override
  Future<String> start({required int playRate}) async {
    running = true;
    return 'test';
  }

  @override
  Future<void> setMicMuted(bool muted) async {}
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
    await _interruptions.close();
  }
}

RemoteHostSession _makeSession(String id, String name, AudioFloor floor) {
  final cfg = PhoneHostConfig(id: id, name: name, relay: 'wss://example.invalid', key: id.padRight(43, 'k'));
  final a = RemoteAssistant(relay: cfg.relay, key: cfg.key, floor: floor, hostId: id, syncGlobalSettings: false);
  return RemoteHostSession(config: cfg, assistant: a);
}

Widget _wrap(Widget child) => MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData.dark(),
      home: Scaffold(body: child),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Exclusive mobile microphone (no automatic multi-Minerva blue mode)', () {
    test('AudioFloor allows at most one active listener at a time', () async {
      final backend = _TestAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      var mutedA = 0;
      var mutedB = 0;
      var mutedC = 0;
      floor
        ..register('a', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {}, onMuteMic: () => mutedA++)
        ..register('b', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {}, onMuteMic: () => mutedB++)
        ..register('c', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {}, onMuteMic: () => mutedC++);

      expect(floor.listeningCount, 0);
      expect(floor.activeListener, isNull);

      // A becomes active listener.
      floor.setListening('a', true);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'a');

      // Passive B join yields to A and is asked to mute.
      floor.setListening('b', true);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'a');
      expect(mutedB, 1);
      expect(mutedA, 0);

      // Explicit claim by B mutes A and makes B the sole listener.
      floor.setListening('b', true, claimExclusive: true);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'b');
      expect(mutedA, 1);

      // Explicit claim by C mutes B and makes C the sole listener.
      floor.setListening('c', true, claimExclusive: true);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'c');
      expect(mutedB, 2);

      // Unregistering C leaves 0 listeners.
      floor.unregister('c');
      expect(floor.listeningCount, 0);
      expect(floor.activeListener, isNull);
    });

    test('tapping another Minerva unmutes it in yellow mode and auto-mutes every other Minerva without sending multi_wake',
        () async {
      final backend = _TestAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final sA = _makeSession('a', 'Mac Casa', floor);
      final sB = _makeSession('b', 'Mac Oficina', floor);
      final sC = _makeSession('c', 'Mac Estudio', floor);
      addTearDown(() async {
        sA.assistant.dispose();
        sB.assistant.dispose();
        sC.assistant.dispose();
        floor.dispose();
        await backend.close();
      });

      final events = <String>[];
      sA.assistant.onSendForTest = (m) => events.add('a:${m['t']}:${m['on']}');
      sB.assistant.onSendForTest = (m) => events.add('b:${m['t']}:${m['on']}');
      sC.assistant.onSendForTest = (m) => events.add('c:${m['t']}:${m['on']}');

      // A connects first -> unmuted in normal yellow mode (wakeActive == false).
      sA.assistant
        ..handleMessage({'t': 'hello', 'rate': 24000})
        ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false});
      expect(sA.assistant.micMuted, isFalse);
      expect(sA.assistant.wakeActive, isFalse);
      expect(sA.assistant.presence.wake, isFalse);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'a');

      // B and C connect -> automatically muted so only A stays unmuted (yellow).
      sB.assistant
        ..handleMessage({'t': 'hello', 'rate': 24000})
        ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false});
      sC.assistant
        ..handleMessage({'t': 'hello', 'rate': 24000})
        ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false});
      expect(sA.assistant.micMuted, isFalse);
      expect(sB.assistant.micMuted, isTrue);
      expect(sC.assistant.micMuted, isTrue);
      expect(sA.assistant.wakeActive, isFalse);
      expect(sB.assistant.wakeActive, isFalse);
      expect(sC.assistant.wakeActive, isFalse);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'a');
      expect(events.where((e) => e.contains('multi_wake')), isEmpty);
      events.clear();

      // User taps B -> A is muted FIRST, then B is unmuted in yellow mode (no blue mode!).
      sB.assistant.toggleMicMute();
      expect(sA.assistant.micMuted, isTrue);
      expect(sB.assistant.micMuted, isFalse);
      expect(sC.assistant.micMuted, isTrue);
      expect(sB.assistant.wakeActive, isFalse);
      expect(sB.assistant.presence.wake, isFalse);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'b');
      expect(events, [
        'a:mic_mute:true',
        'b:mic_mute:false',
      ]);
      events.clear();

      // User taps C -> B is muted FIRST, then C is unmuted in yellow mode.
      sC.assistant.toggleMicMute();
      expect(sA.assistant.micMuted, isTrue);
      expect(sB.assistant.micMuted, isTrue);
      expect(sC.assistant.micMuted, isFalse);
      expect(sC.assistant.wakeActive, isFalse);
      expect(floor.listeningCount, 1);
      expect(floor.activeListener, 'c');
      expect(events, [
        'b:mic_mute:true',
        'c:mic_mute:false',
      ]);
      events.clear();

      // User taps C again -> C mutes, leaving 0 Minervas listening.
      sC.assistant.toggleMicMute();
      expect(sA.assistant.micMuted, isTrue);
      expect(sB.assistant.micMuted, isTrue);
      expect(sC.assistant.micMuted, isTrue);
      expect(floor.listeningCount, 0);
      expect(floor.activeListener, isNull);
      expect(events, ['c:mic_mute:true']);
      events.clear();

      // Manual desktop blue mode (e.g. wakeMode.on) still displays accurately on the active Minerva.
      sA.assistant.toggleMicMute();
      sA.assistant.handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': true});
      expect(sA.assistant.micMuted, isFalse);
      expect(sA.assistant.wakeActive, isTrue);
      expect(sA.assistant.presence.wake, isTrue);
      expect(sB.assistant.micMuted, isTrue);
      expect(sC.assistant.micMuted, isTrue);
    });

    testWidgets('RemoteMultiView orb and mic button taps switch exclusive yellow mic between Minervas', (tester) async {
      tester.view.physicalSize = const Size(377, 702);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final backend = _TestAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final s1 = _makeSession('casa', 'Mac Casa', floor);
      final s2 = _makeSession('oficina', 'Mac Oficina', floor);
      final s3 = _makeSession('estudio', 'Mac Estudio', floor);
      final sessions = [s1, s2, s3];
      addTearDown(() async {
        for (final s in sessions) {
          s.assistant.dispose();
        }
        floor.dispose();
        await backend.close();
      });

      for (final s in sessions) {
        s.assistant
          ..handleMessage({'t': 'hello', 'rate': 24000})
          ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': false});
      }

      await tester.pumpWidget(_wrap(RemoteMultiView(
        sessions: sessions,
        focusedDisplayHostId: null,
        onFocusDisplay: (_) {},
        onOpenHosts: () {},
        onSoloMic: (id) {
          final target = sessions.firstWhere((s) => s.config.id == id).assistant;
          if (target.micMuted) target.toggleMicMute();
        },
      )));
      await tester.pump();

      // Initially only Mac Casa is unmuted (yellow); Oficina and Estudio are muted.
      expect(s1.assistant.micMuted, isFalse);
      expect(s2.assistant.micMuted, isTrue);
      expect(s3.assistant.micMuted, isTrue);
      expect(s1.assistant.wakeActive, isFalse);

      // Tap Mac Oficina's orb -> Mac Oficina unmutes (yellow), Mac Casa auto-mutes.
      await tester.tap(find.byKey(RemoteMultiView.orbKey('oficina')));
      await tester.pump();
      expect(s1.assistant.micMuted, isTrue);
      expect(s2.assistant.micMuted, isFalse);
      expect(s3.assistant.micMuted, isTrue);
      expect(s2.assistant.wakeActive, isFalse);

      // Tap Mac Estudio's mic button -> Mac Estudio unmutes (yellow), Mac Oficina auto-mutes.
      await tester.tap(find.byKey(RemoteMultiView.micButtonKey('estudio')));
      await tester.pump();
      expect(s1.assistant.micMuted, isTrue);
      expect(s2.assistant.micMuted, isTrue);
      expect(s3.assistant.micMuted, isFalse);
      expect(s3.assistant.wakeActive, isFalse);

      // Tap Mac Estudio's orb again -> all 3 are muted.
      await tester.tap(find.byKey(RemoteMultiView.orbKey('estudio')));
      await tester.pump();
      expect(s1.assistant.micMuted, isTrue);
      expect(s2.assistant.micMuted, isTrue);
      expect(s3.assistant.micMuted, isTrue);

      await tester.pumpWidget(const SizedBox());
    });
  });
}
