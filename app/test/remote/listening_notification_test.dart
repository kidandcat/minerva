import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/listening_notification.dart';
import 'package:minerva/remote/remote_assistant.dart';

class _FakeAudioBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  final _interruptions = StreamController<(bool, bool)>.broadcast();

  @override
  bool isPlaying = false;
  @override
  bool isPaused = false;
  @override
  bool running = false;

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
    return 'fake $playRate';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final l10nEs = lookupAppLocalizations(const Locale('es'));
  final l10nEn = lookupAppLocalizations(const Locale('en'));

  group('ListeningNotificationState.resolve', () {
    test('returns null when audio is not running or no session is actively listening', () {
      const active = ListeningSessionSnapshot(
        ready: true,
        micMuted: false,
        muted: false,
        wakeActive: false,
        assistantName: 'Minerva',
      );
      expect(
        ListeningNotificationState.resolve(
          audioRunning: false,
          sessions: const [active],
          l10n: l10nEs,
          fallbackName: 'Minerva',
        ),
        isNull,
      );
      expect(
        ListeningNotificationState.resolve(
          audioRunning: true,
          sessions: const [],
          l10n: l10nEs,
          fallbackName: 'Minerva',
        ),
        isNull,
      );
      expect(
        ListeningNotificationState.resolve(
          audioRunning: true,
          sessions: const [
            ListeningSessionSnapshot(
              ready: false,
              micMuted: false,
              muted: false,
              wakeActive: false,
              assistantName: 'Minerva',
            ),
          ],
          l10n: l10nEs,
          fallbackName: 'Minerva',
        ),
        isNull,
      );
      expect(
        ListeningNotificationState.resolve(
          audioRunning: true,
          sessions: const [
            ListeningSessionSnapshot(
              ready: true,
              micMuted: true,
              muted: false,
              wakeActive: false,
              assistantName: 'Minerva',
            ),
          ],
          l10n: l10nEs,
          fallbackName: 'Minerva',
        ),
        isNull,
      );
      expect(
        ListeningNotificationState.resolve(
          audioRunning: true,
          sessions: const [
            ListeningSessionSnapshot(
              ready: true,
              micMuted: false,
              muted: true,
              wakeActive: false,
              assistantName: 'Minerva',
            ),
          ],
          l10n: l10nEs,
          fallbackName: 'Minerva',
        ),
        isNull,
      );
    });

    test('resolves localized active and wake-word copy in Spanish and English', () {
      const listening = ListeningSessionSnapshot(
        ready: true,
        micMuted: false,
        muted: false,
        wakeActive: false,
        assistantName: 'Minerva',
      );
      const wake = ListeningSessionSnapshot(
        ready: true,
        micMuted: false,
        muted: false,
        wakeActive: true,
        assistantName: 'Minerva',
      );

      final activeEs = ListeningNotificationState.resolve(
        audioRunning: true,
        sessions: const [listening],
        l10n: l10nEs,
        fallbackName: 'Minerva',
      );
      expect(
        activeEs,
        const ListeningNotificationState(
          title: 'Minerva',
          text: 'Escuchando…',
          muteLabel: 'Silenciar',
          wakeMode: false,
        ),
      );

      final wakeEs = ListeningNotificationState.resolve(
        audioRunning: true,
        sessions: const [wake],
        l10n: l10nEs,
        fallbackName: 'Minerva',
      );
      expect(
        wakeEs,
        const ListeningNotificationState(
          title: 'Minerva',
          text: 'Modo espera (di Minerva)…',
          muteLabel: 'Silenciar',
          wakeMode: true,
        ),
      );

      final activeEn = ListeningNotificationState.resolve(
        audioRunning: true,
        sessions: const [listening],
        l10n: l10nEn,
        fallbackName: 'Minerva',
      );
      expect(
        activeEn,
        const ListeningNotificationState(
          title: 'Minerva',
          text: 'Listening…',
          muteLabel: 'Mute',
          wakeMode: false,
        ),
      );

      final wakeEn = ListeningNotificationState.resolve(
        audioRunning: true,
        sessions: const [wake],
        l10n: l10nEn,
        fallbackName: 'Minerva',
      );
      expect(
        wakeEn,
        const ListeningNotificationState(
          title: 'Minerva',
          text: 'Standby (say Minerva)…',
          muteLabel: 'Mute',
          wakeMode: true,
        ),
      );
    });

    test('uses the listening host custom name and ignores muted or offline peers', () {
      final resolved = ListeningNotificationState.resolve(
        audioRunning: true,
        sessions: const [
          ListeningSessionSnapshot(
            ready: true,
            micMuted: true,
            muted: false,
            wakeActive: false,
            assistantName: 'Minerva',
          ),
          ListeningSessionSnapshot(
            ready: true,
            micMuted: false,
            muted: false,
            wakeActive: true,
            assistantName: 'Athena',
          ),
        ],
        l10n: l10nEs,
        fallbackName: 'Minerva',
      );
      expect(
        resolved,
        const ListeningNotificationState(
          title: 'Athena',
          text: 'Modo espera (di Athena)…',
          muteLabel: 'Silenciar',
          wakeMode: true,
        ),
      );
    });
  });

  group('ListeningNotificationController', () {
    const channel = MethodChannel('minerva/listening_notification_test');
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async {
          calls.add(call);
          return null;
        },
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });

    test('shows, deduplicates, updates on wake/locale change, hides immediately, and cleans up on dispose', () async {
      var currentL10n = l10nEs;
      final ctrl = ListeningNotificationController(
        channel: channel,
        enabled: true,
        l10nProvider: () => currentL10n,
        fallbackNameProvider: () => 'Minerva',
      );
      addTearDown(ctrl.dispose);

      const active = [
        ListeningSessionSnapshot(
          ready: true,
          micMuted: false,
          muted: false,
          wakeActive: false,
          assistantName: 'Minerva',
        ),
      ];
      const wake = [
        ListeningSessionSnapshot(
          ready: true,
          micMuted: false,
          muted: false,
          wakeActive: true,
          assistantName: 'Minerva',
        ),
      ];
      const muted = [
        ListeningSessionSnapshot(
          ready: true,
          micMuted: true,
          muted: false,
          wakeActive: false,
          assistantName: 'Minerva',
        ),
      ];

      // Initially listening -> posts show.
      await ctrl.sync(audioRunning: true, sessions: active);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'show');
      expect(calls.single.arguments, {
        'title': 'Minerva',
        'text': 'Escuchando…',
        'muteLabel': 'Silenciar',
        'wakeMode': false,
      });

      // Repeated identical sync -> deduplicated (no channel spam).
      await ctrl.sync(audioRunning: true, sessions: active);
      expect(calls, hasLength(1));

      // Switches to blue/wake mode -> updates notification text.
      await ctrl.sync(audioRunning: true, sessions: wake);
      expect(calls, hasLength(2));
      expect(calls.last.method, 'show');
      expect(calls.last.arguments, {
        'title': 'Minerva',
        'text': 'Modo espera (di Minerva)…',
        'muteLabel': 'Silenciar',
        'wakeMode': true,
      });

      // Language changes to English -> updates notification text in place.
      currentL10n = l10nEn;
      await ctrl.sync(audioRunning: true, sessions: wake);
      expect(calls, hasLength(3));
      expect(calls.last.arguments, {
        'title': 'Minerva',
        'text': 'Standby (say Minerva)…',
        'muteLabel': 'Mute',
        'wakeMode': true,
      });

      // Mic muted -> hides immediately.
      await ctrl.sync(audioRunning: true, sessions: muted);
      expect(calls, hasLength(4));
      expect(calls.last.method, 'hide');
      expect(ctrl.current, isNull);

      // Repeated hidden sync -> deduplicated.
      await ctrl.sync(audioRunning: false, sessions: const []);
      expect(calls, hasLength(4));

      // Show again, then dispose -> automatically hides.
      await ctrl.sync(audioRunning: true, sessions: active);
      expect(calls, hasLength(5));
      expect(calls.last.method, 'show');

      ctrl.dispose();
      await pumpEventQueue();
      expect(calls, hasLength(6));
      expect(calls.last.method, 'hide');
    });

    test('handles native mute action and re-shows cleanly on subsequent unmute', () async {
      final ctrl = ListeningNotificationController(
        channel: channel,
        enabled: true,
        l10nProvider: () => l10nEs,
        fallbackNameProvider: () => 'Minerva',
      );
      addTearDown(ctrl.dispose);

      var muteRequests = 0;
      ctrl.setOnMuteRequested(() => muteRequests++);

      const active = [
        ListeningSessionSnapshot(
          ready: true,
          micMuted: false,
          muted: false,
          wakeActive: false,
          assistantName: 'Minerva',
        ),
      ];

      await ctrl.sync(audioRunning: true, sessions: active);
      expect(calls.map((c) => c.method).toList(), ['show']);

      // Simulate user tapping "Silenciar" on the Android notification.
      final codec = const StandardMethodCodec();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('mute')),
        (_) {},
      );
      expect(muteRequests, 1);
      expect(ctrl.current, isNull);

      // Unmuting again pushes 'show' even if the same payload was shown before mute.
      await ctrl.sync(audioRunning: true, sessions: active);
      expect(calls.map((c) => c.method).toList(), ['show', 'show']);
    });

    test('is a complete no-op when disabled (non-Android platforms)', () async {
      final ctrl = ListeningNotificationController(
        channel: channel,
        enabled: false,
        l10nProvider: () => l10nEs,
        fallbackNameProvider: () => 'Minerva',
      );
      addTearDown(ctrl.dispose);

      await ctrl.sync(
        audioRunning: true,
        sessions: const [
          ListeningSessionSnapshot(
            ready: true,
            micMuted: false,
            muted: false,
            wakeActive: false,
            assistantName: 'Minerva',
          ),
        ],
      );
      await ctrl.hide();
      expect(calls, isEmpty);
    });

    test('tracks live RemoteAssistant + AudioFloor lifecycle end-to-end (connect, blue mode, mute, switch host, disconnect)',
        () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      final b = RemoteAssistant(
        relay: 'wss://b.invalid',
        key: 'b' * 43,
        floor: floor,
        hostId: 'b',
        syncGlobalSettings: false,
      );
      final ctrl = ListeningNotificationController(
        channel: channel,
        enabled: true,
        l10nProvider: () => l10nEs,
        fallbackNameProvider: () => 'Minerva',
      );

      void syncNow() {
        unawaited(ctrl.sync(
          audioRunning: floor.backend.running,
          sessions: [
            for (final r in [a, b])
              ListeningSessionSnapshot(
                ready: r.ready,
                micMuted: r.micMuted,
                muted: r.muted,
                wakeActive: r.wakeActive,
                assistantName: r.assistantName,
              ),
          ],
        ));
      }

      ctrl.setOnMuteRequested(() {
        for (final r in [a, b]) {
          if (r.ready && !r.micMuted) r.toggleMicMute();
        }
        syncNow();
      });
      floor.addListener(syncNow);
      a.addListener(syncNow);
      b.addListener(syncNow);

      addTearDown(() async {
        floor.removeListener(syncNow);
        a.removeListener(syncNow);
        b.removeListener(syncNow);
        ctrl.dispose();
        a.dispose();
        b.dispose();
        floor.dispose();
        await backend.close();
      });

      // 1. Desktop A greets -> audio starts -> notification appears ("Escuchando…").
      a.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();
      expect(calls.last.method, 'show');
      expect(calls.last.arguments, {
        'title': 'Minerva',
        'text': 'Escuchando…',
        'muteLabel': 'Silenciar',
        'wakeMode': false,
      });

      // 2. Desktop A enters blue mode (wake-word) -> notification updates in place.
      a.handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false, 'wake': true});
      await pumpEventQueue();
      expect(calls.last.method, 'show');
      expect(calls.last.arguments, {
        'title': 'Minerva',
        'text': 'Modo espera (di Minerva)…',
        'muteLabel': 'Silenciar',
        'wakeMode': true,
      });

      // 3. Desktop B connects (auto-muted under exclusive mic) and has custom name "Athena";
      //    tapping B switches exclusive mic to B without hiding the notification!
      b.handleMessage({'t': 'hello', 'rate': 24000});
      b.handleMessage({'t': 'settings', 'assistant_name': 'Athena'});
      await pumpEventQueue();
      calls.clear();

      b.toggleMicMute();
      await pumpEventQueue();
      expect(a.micMuted, isTrue);
      expect(b.micMuted, isFalse);
      expect(calls.where((c) => c.method == 'hide'), isEmpty, reason: 'switching host must not flicker notification');
      expect(calls.last.method, 'show');
      expect(calls.last.arguments, {
        'title': 'Athena',
        'text': 'Escuchando…',
        'muteLabel': 'Silenciar',
        'wakeMode': false,
      });

      // 4. User taps Mute on the notification -> B gets muted and notification hides immediately.
      calls.clear();
      final sentB = <Map<String, Object?>>[];
      b.onSendForTest = sentB.add;
      final codec = const StandardMethodCodec();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('mute')),
        (_) {},
      );
      await pumpEventQueue();
      expect(b.micMuted, isTrue);
      expect(sentB, [
        {'t': 'mic_mute', 'on': true},
      ]);
      expect(calls.last.method, 'hide');

      // 5. Unmute B -> shows again; then desktop B disconnects -> hides immediately.
      b.toggleMicMute();
      await pumpEventQueue();
      expect(calls.last.method, 'show');

      b.handleMessage({'t': 'peer', 'up': false});
      await pumpEventQueue();
      expect(calls.last.method, 'hide');

      // 6. Unmute A -> shows again; then floor shuts down (app closed) -> hides immediately.
      a.toggleMicMute();
      await pumpEventQueue();
      expect(calls.last.method, 'show');

      await floor.shutdown();
      await pumpEventQueue();
      expect(calls.last.method, 'hide');
    });
  });
}
