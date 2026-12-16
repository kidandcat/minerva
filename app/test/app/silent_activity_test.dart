import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/speaker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const audioChannel = MethodChannel('minerva/audio');

  tearDown(() {
    languageSetting.value = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, null);
  });

  test('activity transitions update state silently without speaking TTS fillers', () async {
    languageSetting.value = 'es';

    final audioCalls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, (call) async {
      audioCalls.add(call.method);
      return null;
    });

    final assistant = Assistant(models: ModelStore());
    addTearDown(assistant.dispose);

    final spoken = <String>[];
    assistant.speakForTest = (gen, text, lang) => spoken.add(text);

    // ToolStart events set visual/state activity labels ("Pensando…", "Mirando la pantalla…",
    // "Preparando la pantalla…", "Buscando en la web…") but never speak them aloud.
    assistant.handleBrainForTest(ToolStart(0, 'ToolSearch'));
    expect(assistant.activity, strings.activityThinking);

    assistant.handleBrainForTest(ToolStart(1, 'get_state'));
    expect(assistant.activity, strings.activityLookingAtScreen);

    assistant.handleBrainForTest(ToolStart(2, 'show'));
    expect(assistant.activity, strings.activityPreparingDisplay);

    assistant.handleBrainForTest(ToolStart(3, 'WebSearch'));
    expect(assistant.activity, strings.activityWebSearch);

    // Wait beyond the former 1 s statusDelay to verify no deferred status TTS fires.
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(spoken, isEmpty);
    expect(audioCalls.where((m) => m == 'play'), isEmpty);

    // Visual orb indicator for thinking remains intact.
    expect(
      Assistant.presenceModeFor(
        playing: false,
        pendingTts: false,
        firstAudioReady: false,
        brainBusy: true,
        muted: false,
        micMuted: false,
      ),
      PresenceMode.thinking,
    );

    // Real model replies still clear activity and speak normally.
    assistant.handleBrainForTest(TextDelta('Ya lo tienes listo.'));
    expect(assistant.activity, isEmpty);
    expect(spoken, ['Ya lo tienes listo.']);
  });

  test('negative status-generation Speech chunks are never played', () async {
    final audioCalls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, (call) async {
      audioCalls.add(call.method);
      return null;
    });

    final assistant = Assistant(models: ModelStore());
    addTearDown(assistant.dispose);

    final statusGen = -assistant.generationForTest - 1;
    assistant.handleSpeechForTest(
      Speech(statusGen, 'Pensando.', Float32List.fromList([0.1, -0.1, 0.2, -0.2])),
    );
    await pumpEventQueue();
    expect(audioCalls.where((m) => m == 'play'), isEmpty);
  });
}
