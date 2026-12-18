import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/remote/assist_overlay_bridge.dart';
import 'package:minerva/remote/assist_overlay_screen.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/phone_hosts.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_multi_view.dart';

class _FakeBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  final _interruptions = StreamController<(bool, bool)>.broadcast();
  int startCalls = 0;
  int shutdownCalls = 0;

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
    startCalls++;
    running = true;
    return 'fake';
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
    shutdownCalls++;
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

Widget _wrapOverlay(Widget child, {Locale locale = const Locale('es')}) => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: locale,
      home: Scaffold(
        backgroundColor: Colors.transparent,
        body: child,
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channelName = 'minerva/assist_test';
  late MethodChannel channel;
  late List<MethodCall> sent;

  setUp(() {
    sent = [];
    channel = const MethodChannel(channelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        sent.add(call);
        if (call.method == 'initial') {
          return {
            'assist': true,
            'overlayActive': true,
            'fromKeyguard': true,
            'screenWidth': 412.0,
            'screenHeight': 915.0,
            'cornerRadii': [36.0, 36.0, 38.0, 38.0],
          };
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    PresenceView.debugProgramLoader = null;
    PresenceView.debugResetProgramCache();
  });

  test('parseCornerRadii parses logical dp lists and ignores empty/invalid input', () {
    expect(AssistOverlayBridge.parseCornerRadii(null), BorderRadius.zero);
    expect(AssistOverlayBridge.parseCornerRadii([0, 0, 0, 0]), BorderRadius.zero);
    expect(
      AssistOverlayBridge.parseCornerRadii([34.0, 34.0, 40.0, 40.0]),
      const BorderRadius.only(
        topLeft: Radius.circular(34),
        topRight: Radius.circular(34),
        bottomRight: Radius.circular(40),
        bottomLeft: Radius.circular(40),
      ),
    );
  });

  test('selectPrimarySession prioritizes explicit primary host, defaults to first paired, and falls back when offline', () async {
    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a1 = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'h1');
    final a2 = RemoteAssistant(relay: 'wss://example.com', key: 'k2', floor: floor, hostId: 'h2');
    final a3 = RemoteAssistant(relay: 'wss://example.com', key: 'k3', floor: floor, hostId: 'h3');
    addTearDown(() async {
      a1.dispose();
      a2.dispose();
      a3.dispose();
      floor.dispose();
      await backend.close();
    });

    a1.handleMessage({'t': 'hello', 'rate': 24000});
    a2.handleMessage({'t': 'hello', 'rate': 24000});
    a1.handleMessage({'t': 'state', 'mode': 'idle', 'mic_muted': true, 'activity': '', 'heard': 'hola'});
    a2.handleMessage({'t': 'state', 'mode': 'thinking', 'mic_muted': false, 'activity': 'Buscando…', 'heard': 'clima'});

    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'h1', name: 'Mac Casa', relay: 'r', key: 'k1'), assistant: a1),
      RemoteHostSession(config: const PhoneHostConfig(id: 'h2', name: 'Mac Oficina', relay: 'r', key: 'k2'), assistant: a2),
      RemoteHostSession(config: const PhoneHostConfig(id: 'h3', name: 'Mac Estudio', relay: 'r', key: 'k3'), assistant: a3),
    ];

    expect(AssistOverlayBridge.selectPrimarySession(const []), isNull);

    // Default when none marked primary: uses the first paired host when connected.
    expect(AssistOverlayBridge.selectPrimarySession(sessions)?.config.id, 'h1');

    // Explicit primaryHostId always wins when connected, even if another host is active.
    expect(AssistOverlayBridge.selectPrimarySession(sessions, primaryHostId: 'h2')?.config.id, 'h2');

    // Persisted config.primary flag also wins without passing primaryHostId explicitly.
    sessions[1].config = sessions[1].config.copyWith(primary: true);
    expect(AssistOverlayBridge.selectPrimarySession(sessions)?.config.id, 'h2');

    // If the designated primary host is offline, falls back to the first connected host.
    a2.handleMessage({'t': 'peer', 'up': false});
    expect(AssistOverlayBridge.selectPrimarySession(sessions)?.config.id, 'h1');

    // If the designated primary host ID does not exist, falls back to the first connected host.
    expect(AssistOverlayBridge.selectPrimarySession(sessions, primaryHostId: 'unknown')?.config.id, 'h1');

    // If primary is offline and first host is offline, picks the first connected remaining host.
    a1.handleMessage({'t': 'peer', 'up': false});
    a3.handleMessage({'t': 'hello', 'rate': 24000});
    expect(AssistOverlayBridge.selectPrimarySession(sessions)?.config.id, 'h3');

    // Cold start (no host connected yet): picks the designated primary host so it can unmute on connect.
    a3.handleMessage({'t': 'peer', 'up': false});
    expect(AssistOverlayBridge.selectPrimarySession(sessions)?.config.id, 'h2');
  });

  test('activateForAssist exclusively unmutes the chosen primary Minerva and mutes any other active host', () async {
    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a1 = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'casa');
    final a2 = RemoteAssistant(relay: 'wss://example.com', key: 'k2', floor: floor, hostId: 'oficina');
    final a3 = RemoteAssistant(relay: 'wss://example.com', key: 'k3', floor: floor, hostId: 'estudio');
    addTearDown(() async {
      a1.dispose();
      a2.dispose();
      a3.dispose();
      floor.dispose();
      await backend.close();
    });

    final events = <String>[];
    a1.onSendForTest = (m) => events.add('casa:${m['t']}:${m['on']}');
    a2.onSendForTest = (m) => events.add('oficina:${m['t']}:${m['on']}');
    a3.onSendForTest = (m) => events.add('estudio:${m['t']}:${m['on']}');

    // casa connects first (unmuted); oficina connects second (auto-muted under exclusive mic).
    a1
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false});
    a2
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false});
    expect(a1.micMuted, isFalse);
    expect(a2.micMuted, isTrue);
    expect(floor.activeListener, 'casa');
    events.clear();

    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'casa', name: 'Mac Casa', relay: 'r', key: 'k1'), assistant: a1),
      RemoteHostSession(
        config: const PhoneHostConfig(id: 'oficina', name: 'Mac Oficina', relay: 'r', key: 'k2', primary: true),
        assistant: a2,
      ),
      RemoteHostSession(config: const PhoneHostConfig(id: 'estudio', name: 'Mac Estudio', relay: 'r', key: 'k3'), assistant: a3),
    ];

    // Invoking Android assist mutes casa FIRST and unmutes oficina (the primary Minerva).
    final chosen = AssistOverlayBridge.activateForAssist(sessions, primaryHostId: 'oficina');
    expect(chosen?.config.id, 'oficina');
    expect(a1.micMuted, isTrue);
    expect(a2.micMuted, isFalse);
    expect(floor.listeningCount, 1);
    expect(floor.activeListener, 'oficina');
    expect(events, ['casa:mic_mute:true', 'oficina:mic_mute:false']);
    events.clear();

    // If primary (oficina) disconnects, invoking assist falls back to first connected (casa) and unmutes it.
    a2.handleMessage({'t': 'peer', 'up': false});
    a3
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false});
    expect(a3.micMuted, isFalse);
    expect(a1.micMuted, isTrue);
    events.clear();

    final fallback = AssistOverlayBridge.activateForAssist(sessions, primaryHostId: 'oficina');
    expect(fallback?.config.id, 'casa');
    expect(a3.micMuted, isTrue);
    expect(a1.micMuted, isFalse);
    expect(floor.listeningCount, 1);
    expect(floor.activeListener, 'casa');
    expect(events, ['estudio:mic_mute:true', 'casa:mic_mute:false']);
  });

  test('activateForAssist cold start unmutes primary host exclusively even if a secondary connects first', () async {
    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a1 = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'casa');
    final a2 = RemoteAssistant(relay: 'wss://example.com', key: 'k2', floor: floor, hostId: 'oficina');
    addTearDown(() async {
      a1.dispose();
      a2.dispose();
      floor.dispose();
      await backend.close();
    });

    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'casa', name: 'Mac Casa', relay: 'r', key: 'k1'), assistant: a1),
      RemoteHostSession(
        config: const PhoneHostConfig(id: 'oficina', name: 'Mac Oficina', relay: 'r', key: 'k2', primary: true),
        assistant: a2,
      ),
    ];

    final chosen = AssistOverlayBridge.activateForAssist(sessions, primaryHostId: 'oficina');
    expect(chosen?.config.id, 'oficina');

    // Secondary connects first and listens temporarily.
    a1
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false});
    expect(a1.micMuted, isFalse);

    // Primary connects next (even if desktop starts muted) -> claims exclusive mic and mutes secondary.
    a2
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'idle', 'mic_muted': true});
    expect(a2.micMuted, isFalse);
    expect(a1.micMuted, isTrue);
    expect(floor.listeningCount, 1);
    expect(floor.activeListener, 'oficina');
  });

  test('AssistOverlayBridge reads initial metadata & corner radii, expands, hides and dismisses', () async {
    final bridge = AssistOverlayBridge(channel: channel);
    final init = await bridge.readInitial();
    expect(init.assist, isTrue);
    expect(init.overlayActive, isTrue);
    expect(init.fromKeyguard, isTrue);
    expect(init.screenSize, const Size(412, 915));
    expect(init.cornerRadii.topLeft, const Radius.circular(36));
    expect(init.cornerRadii.bottomRight, const Radius.circular(38));
    expect(bridge.active, isTrue);

    // Expanding for display sends expand{forDisplay: true} and marks overlay inactive.
    await bridge.expandForDisplay();
    expect(bridge.active, isFalse);
    final expandCall = sent.lastWhere((c) => c.method == 'expand');
    expect(expandCall.arguments, {'forDisplay': true});

    // Hiding for phone_* sends hide{keepSessionAlive: true}.
    await bridge.readInitial();
    await bridge.hideForPhoneControl();
    expect(bridge.active, isFalse);
    final hideCall = sent.lastWhere((c) => c.method == 'hide');
    expect(hideCall.arguments, {'keepSessionAlive': true});

    // Explicit dismiss sends dismiss{keepSessionAlive: false}.
    await bridge.readInitial();
    await bridge.dismiss();
    expect(bridge.active, isFalse);
    final dismissCall = sent.lastWhere((c) => c.method == 'dismiss');
    expect(dismissCall.arguments, {'keepSessionAlive': false});
  });

  test('RemoteAssistant expands overlay only on live display views, hides on phone_*, and unmutes on listenNow', () async {
    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'h1');
    final outgoing = <Map<String, Object?>>[];
    a.onSendForTest = outgoing.add;
    addTearDown(() async {
      a.dispose();
      floor.dispose();
      await backend.close();
    });

    var expandCount = 0;
    var phoneHideCount = 0;
    a.onNeedFullScreenDisplay = () async => expandCount++;
    a.onPhoneToolStart = () async => phoneHideCount++;

    // Assistant invoked while not ready yet -> should unmute automatically on first muted state.
    a.listenNow(unmute: true);
    a.handleMessage({'t': 'hello', 'rate': 24000});
    a.handleMessage({'t': 'state', 'mode': 'idle', 'mic_muted': true});
    expect(a.micMuted, isFalse);
    expect(outgoing.any((m) => m['t'] == 'mic_mute' && m['on'] == false), isTrue);

    // Replayed display tool (no id) must NOT expand the overlay.
    a.handleMessage({
      't': 'tool',
      'name': 'show',
      'args': {'title': 'Old card', 'body': 'Replayed'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(expandCount, 0);

    // Live display tool (with id) MUST expand the overlay.
    a.handleMessage({
      't': 'tool',
      'id': 42,
      'name': 'show',
      'args': {'title': 'Weather', 'body': '22 C'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(expandCount, 1);

    // Live phone_* tool MUST hide the overlay so PhoneControlService has a clear screen.
    a.handleMessage({
      't': 'tool',
      'id': 43,
      'name': 'phone_ui_tree',
      'args': const <String, dynamic>{},
    });
    await Future<void>.delayed(Duration.zero);
    expect(phoneHideCount, 1);

    // Suspending standalone overlay shuts down audio cleanly and marks link suspended.
    await a.suspend();
    await floor.shutdown();
    expect(a.link.suspended, isTrue);
    expect(backend.running, isFalse);
    expect(backend.shutdownCalls, 1);
  });

  testWidgets('AssistOverlayScreen renders real transparent PresenceView and MinervaEdgeGlow with no card', (tester) async {
    PresenceView.debugResetProgramCache();
    PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');

    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'h1');
    a.handleMessage({'t': 'hello', 'rate': 24000});
    a.handleMessage({'t': 'state', 'mode': 'listening', 'heard': 'Pon una alarma'});
    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'h1', name: 'Mac', relay: 'r', key: 'k1'), assistant: a),
    ];

    var micToggled = 0;
    var expanded = 0;
    var dismissed = 0;

    const corners = BorderRadius.all(Radius.circular(36));
    await tester.pumpWidget(
      _wrapOverlay(
        AssistOverlayScreen(
          sessions: sessions,
          cornerRadii: corners,
          onToggleMic: () => micToggled++,
          onConfirmOwner: () {},
          onExpand: () => expanded++,
          onDismiss: () => dismissed++,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));

    // Transparent Scaffold, real full PresenceView on transparent backdrop, luminous perimeter glow, no Card.
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(scaffold.backgroundColor, Colors.transparent);
    expect(find.byType(Card), findsNothing);

    final presence = tester.widget<PresenceView>(find.byType(PresenceView));
    expect(presence.signal, same(a.presence));
    expect(presence.compact, isFalse);
    expect(presence.background, Colors.transparent);

    final glow = tester.widget<MinervaEdgeGlow>(find.byKey(AssistOverlayScreen.edgeGlowKey));
    expect(glow.signal, same(a.presence));
    expect(glow.cornerRadii, corners);

    expect(find.text('«Pon una alarma»'), findsOneWidget);

    // Tapping the real orb toggles mic mute.
    await tester.tap(find.byKey(AssistOverlayScreen.orbKey));
    await tester.pump();
    expect(micToggled, 1);

    // Tapping Expand calls onExpand.
    await tester.tap(find.byKey(AssistOverlayScreen.expandButtonKey));
    await tester.pump();
    expect(expanded, 1);

    // Tapping the transparent area above the orb dismisses cleanly after fade-out.
    await tester.tapAt(const Offset(200, 120));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    expect(dismissed, 1);

    await tester.pumpWidget(const SizedBox());
    a.dispose();
    floor.dispose();
    await backend.close();
  });

  testWidgets('AssistOverlayScreen auto-dismisses after speaking completes and shows foreign voice chip', (tester) async {
    PresenceView.debugResetProgramCache();
    PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');

    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'h1');
    a.handleMessage({'t': 'hello', 'rate': 24000});
    a.handleMessage({'t': 'state', 'mode': 'speaking', 'foreign': true});
    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'h1', name: 'Mac', relay: 'r', key: 'k1'), assistant: a),
    ];

    var confirmed = 0;
    var dismissed = 0;

    await tester.pumpWidget(
      _wrapOverlay(
        AssistOverlayScreen(
          sessions: sessions,
          cornerRadii: BorderRadius.zero,
          onToggleMic: () {},
          onConfirmOwner: () => confirmed++,
          onExpand: () {},
          onDismiss: () => dismissed++,
          autoDismissDelay: const Duration(milliseconds: 400),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));

    // Foreign voice chip is shown and actionable.
    await tester.tap(find.byKey(AssistOverlayScreen.confirmOwnerKey));
    await tester.pump();
    expect(confirmed, 1);

    // Transition from speaking -> idle triggers auto-dismiss after delay + fade-out.
    a.handleMessage({'t': 'state', 'mode': 'idle', 'foreign': false});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 260));
    expect(dismissed, 1);

    await tester.pumpWidget(const SizedBox());
    a.dispose();
    floor.dispose();
    await backend.close();
  });

  testWidgets('AssistOverlayScreen binds to the designated primary Minerva when multiple hosts are connected', (tester) async {
    PresenceView.debugResetProgramCache();
    PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');

    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a1 = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'casa');
    final a2 = RemoteAssistant(relay: 'wss://example.com', key: 'k2', floor: floor, hostId: 'oficina');
    a1
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'heard': 'desde casa'});
    a2
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': true, 'heard': 'desde oficina'});
    a2.toggleMicMute(); // oficina becomes active listener

    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'casa', name: 'Mac Casa', relay: 'r', key: 'k1'), assistant: a1),
      RemoteHostSession(
        config: const PhoneHostConfig(id: 'oficina', name: 'Mac Oficina', relay: 'r', key: 'k2', primary: true),
        assistant: a2,
      ),
    ];

    await tester.pumpWidget(
      _wrapOverlay(
        AssistOverlayScreen(
          sessions: sessions,
          primaryHostId: 'oficina',
          cornerRadii: BorderRadius.zero,
          onToggleMic: () {},
          onConfirmOwner: () {},
          onExpand: () {},
          onDismiss: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));

    final presence = tester.widget<PresenceView>(find.byType(PresenceView));
    expect(presence.signal, same(a2.presence));
    expect(find.text('«desde oficina»'), findsOneWidget);
    expect(find.textContaining('Mac Oficina'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    a1.dispose();
    a2.dispose();
    floor.dispose();
    await backend.close();
  });
}
