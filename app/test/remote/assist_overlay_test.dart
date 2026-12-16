import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/assist_overlay_bridge.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/phone_hosts.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_multi_view.dart';

class _FakeBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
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
  Stream<void> get idle => _idle.stream;

  @override
  Future<String> start({required int playRate}) async {
    startCalls++;
    running = true;
    return 'fake';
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
    shutdownCalls++;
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
          };
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('buildState reports unpaired when no hosts are configured', () {
    final map = AssistOverlayBridge.buildState(const [], languageOverride: 'es');
    expect(map['paired'], isFalse);
    expect(map['ready'], isFalse);
    expect(map['locale'], 'es');
  });

  test('buildState reflects single and multi-host speaking/worker/wake state', () async {
    final backend = _FakeBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final a1 = RemoteAssistant(relay: 'wss://example.com', key: 'k1', floor: floor, hostId: 'h1');
    final a2 = RemoteAssistant(relay: 'wss://example.com', key: 'k2', floor: floor, hostId: 'h2');
    addTearDown(() async {
      a1.dispose();
      a2.dispose();
      floor.dispose();
      await backend.close();
    });

    a1.handleMessage({'t': 'hello', 'rate': 24000});
    a2.handleMessage({'t': 'hello', 'rate': 24000});
    a1.handleMessage({'t': 'state', 'mode': 'idle', 'activity': '', 'heard': 'hola', 'jobs': 1});
    a2.handleMessage({'t': 'state', 'mode': 'thinking', 'activity': 'Buscando en la web…', 'heard': 'clima', 'jobs': 2});

    final sessions = [
      RemoteHostSession(config: const PhoneHostConfig(id: 'h1', name: 'Mac Casa', relay: 'r', key: 'k1'), assistant: a1),
      RemoteHostSession(config: const PhoneHostConfig(id: 'h2', name: 'Mac Oficina', relay: 'r', key: 'k2'), assistant: a2),
    ];

    final state = AssistOverlayBridge.buildState(sessions, languageOverride: 'es');
    expect(state['paired'], isTrue);
    expect(state['ready'], isTrue);
    // Thinking host takes priority over idle host.
    expect(state['mode'], 'thinking');
    expect(state['activity'], 'Buscando en la web…');
    expect(state['activeHostName'], 'Mac Oficina');
    expect(state['multiHostCount'], 2);
    expect(state['workers'], 3);
    // Both hosts are listening -> automatic multi-Minerva wake-word mode is active.
    expect(state['wake'], isTrue);
  });

  test('AssistOverlayBridge reads initial metadata, deduplicates state pushes, expands and hides', () async {
    final bridge = AssistOverlayBridge(channel: channel);
    final init = await bridge.readInitial();
    expect(init.assist, isTrue);
    expect(init.overlayActive, isTrue);
    expect(init.fromKeyguard, isTrue);
    expect(init.screenSize, const Size(412, 915));
    expect(bridge.active, isTrue);

    // First push sends state; identical second push is deduplicated.
    bridge.pushState(const []);
    bridge.pushState(const []);
    expect(sent.where((c) => c.method == 'state').length, 1);

    // Expanding for display sends expand{forDisplay: true} and marks overlay inactive.
    await bridge.expandForDisplay();
    expect(bridge.active, isFalse);
    final expandCall = sent.lastWhere((c) => c.method == 'expand');
    expect(expandCall.arguments, {'forDisplay': true});

    // Subsequent hideForPhoneControl after re-activating sends hide{keepSessionAlive: true}.
    final init2 = await bridge.readInitial();
    expect(init2.overlayActive, isTrue);
    await bridge.hideForPhoneControl();
    expect(bridge.active, isFalse);
    final hideCall = sent.lastWhere((c) => c.method == 'hide');
    expect(hideCall.arguments, {'keepSessionAlive': true});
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
}
