import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/desktop_window.dart';
import 'package:minerva/audio/native_audio.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/telegram/telegram.dart';
import 'package:minerva/voice/model_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const audioChannel = MethodChannel('minerva/audio');
  const audioEvents = EventChannel('minerva/audio_events');
  const windowChannel = MethodChannel('minerva/window');

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(audioChannel, null);
    messenger.setMockStreamHandler(audioEvents, null);
    messenger.setMockMethodCallHandler(windowChannel, null);
  });

  test('NativeAudio.setMicMuted drops mic events while keeping output playback running', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <(String, Object?)>[];
    MockStreamHandlerEventSink? sink;

    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      calls.add((call.method, call.arguments));
      if (call.method == 'start') return 'in=48000Hz/9ch play=44100Hz';
      return null;
    });
    messenger.setMockStreamHandler(
      audioEvents,
      MockStreamHandler.inline(
        onListen: (args, events) => sink = events,
        onCancel: (args) => sink = null,
      ),
    );

    final audio = NativeAudio();
    final micFrames = <Float32List>[];
    final outFrames = <(Float32List, int)>[];
    final idleEvents = <void>[];
    final subs = [
      audio.mic.listen(micFrames.add),
      audio.output.listen(outFrames.add),
      audio.idle.listen(idleEvents.add),
    ];
    addTearDown(() async {
      for (final s in subs) {
        await s.cancel();
      }
    });

    await audio.start(playRate: 44100);
    expect(sink, isNotNull);

    // Unmuted: mic frames arrive normally.
    sink!.success({'t': 'mic', 'd': Float32List.fromList([0.1, 0.2])});
    await pumpEventQueue();
    expect(micFrames, hasLength(1));

    // Mute mic only: native call sent, mic frames dropped, output & play still work.
    await audio.setMicMuted(true);
    expect(audio.micMuted, isTrue);
    expect(calls.last, ('setMicMuted', true));

    sink!.success({'t': 'mic', 'd': Float32List.fromList([0.3, 0.4])});
    sink!.success({'t': 'out', 'd': Float32List.fromList([0.5, 0.6]), 'sr': 44100});
    await audio.play(Float32List.fromList([0.25, -0.25]));
    sink!.success({'t': 'idle'});
    await pumpEventQueue();

    expect(micFrames, hasLength(1), reason: 'mic frames must be dropped while mic is muted');
    expect(outFrames, hasLength(1), reason: 'speaker output events must continue while mic is muted');
    expect(idleEvents, hasLength(1));
    expect(calls.any((c) => c.$1 == 'play'), isTrue);

    // Unmute mic: mic frames resume immediately.
    await audio.setMicMuted(false);
    expect(audio.micMuted, isFalse);
    expect(calls.last, ('setMicMuted', false));

    sink!.success({'t': 'mic', 'd': Float32List.fromList([0.7, 0.8])});
    await pumpEventQueue();
    expect(micFrames, hasLength(2));
  });

  test('DesktopWindow.setMicMuted sends state and toggleMicMute invokes callback', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <(String, Object?)>[];

    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      calls.add((call.method, call.arguments));
      if (call.method == 'state') {
        return {'open': true, 'overlay': false, 'reason': 'phone', 'insets': [0, 0, 0, 0], 'panel': [0, 0, 800, 600]};
      }
      if (call.method == 'outputSilent') return false;
      return null;
    });

    final window = DesktopWindow();
    addTearDown(window.dispose);
    var toggles = 0;
    window.onToggleMicMute = () => toggles++;
    await window.init();

    await window.setMicMuted(true);
    await window.setMicMuted(false);
    expect(calls.where((c) => c.$1 == 'setMicMuted').toList(), [('setMicMuted', true), ('setMicMuted', false)]);

    // Simulate native menu bar / context menu calling toggleMicMute.
    await messenger.handlePlatformMessage(
      windowChannel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('toggleMicMute')),
      (_) {},
    );
    expect(toggles, 1);
  });

  test('Assistant.toggleMicMute mutes mic without setting output muted or Telegram [muted]', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final audioCalls = <(String, Object?)>[];
    final windowCalls = <(String, Object?)>[];

    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      audioCalls.add((call.method, call.arguments));
      return null;
    });
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      windowCalls.add((call.method, call.arguments));
      return null;
    });

    final assistant = Assistant(models: ModelStore());
    addTearDown(assistant.dispose);
    var notifications = 0;
    assistant.addListener(() => notifications++);

    expect(assistant.micMuted, isFalse);
    expect(assistant.muted, isFalse);

    assistant.toggleMicMute();
    await pumpEventQueue();
    expect(assistant.micMuted, isTrue);
    expect(assistant.presence.micMuted, isTrue);
    expect(assistant.audio.micMuted, isTrue);
    expect(assistant.muted, isFalse, reason: 'mic mute must never trigger output [muted] mode');
    expect(assistant.presence.muted, isFalse);
    expect(
      Telegram.turnTag(telegram: false, muted: assistant.muted, reachable: true, phone: '', mutedNote: '[muted]'),
      '',
    );
    expect(audioCalls, [('setMicMuted', true)]);
    expect(windowCalls, [('setMicMuted', true)]);
    expect(notifications, 1);

    // Calling setMicMuted(true) again is a no-op.
    assistant.setMicMuted(true);
    expect(notifications, 1);

    assistant.toggleMicMute();
    await pumpEventQueue();
    expect(assistant.micMuted, isFalse);
    expect(assistant.presence.micMuted, isFalse);
    expect(assistant.audio.micMuted, isFalse);
    expect(audioCalls.last, ('setMicMuted', false));
    expect(windowCalls.last, ('setMicMuted', false));
    expect(notifications, 2);
  });

  test('Assistant.presenceModeFor rests in idle when micMuted, while thinking/speaking take precedence', () {
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: false,
        muted: false,
        micMuted: false,
      ),
      PresenceMode.listening,
    );
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: false,
        muted: false,
        micMuted: true,
      ),
      PresenceMode.idle,
    );
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: true,
        muted: false,
        micMuted: true,
      ),
      PresenceMode.thinking,
    );
    expect(
      Assistant.presenceModeFor(
        playing: true,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: false,
        muted: false,
        micMuted: true,
      ),
      PresenceMode.speaking,
    );
  });
}
