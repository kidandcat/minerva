import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/protocol.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the phone mutes and unmutes the desktop mic: mic_mute, and the state pushed back wins', () {
    final r = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(r.dispose);
    final sent = <Map<String, Object?>>[];
    r.onSendForTest = sent.add;

    // Before the host's hello: nothing to send to.
    r.toggleMicMute();
    expect(sent, isEmpty);
    expect(r.micMuted, isFalse);

    // Muted on the Mac (space bar): the phone shows it, and a tap unmutes.
    r.handleMessage({'t': 'hello'});
    r.handleMessage({'t': 'state', 'mode': 'idle', 'mic_muted': true});
    expect(r.micMuted, isTrue);
    expect(r.presence.micMuted, isTrue);
    r.toggleMicMute();
    expect(sent, [
      {'t': 'mic_mute', 'on': false},
    ]);
    expect(r.micMuted, isFalse);
    expect(r.presence.micMuted, isFalse);

    // And mutes again.
    sent.clear();
    r.toggleMicMute();
    expect(sent, [
      {'t': 'mic_mute', 'on': true},
    ]);

    // The host's state is the truth.
    r.handleMessage({'t': 'state', 'mode': 'idle', 'mic_muted': false});
    expect(r.micMuted, isFalse);
  });

  test('PhoneHost passes mic_mute on only while the phone is active', () {
    final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 43, playRate: 24000, log: DisplayLog());
    addTearDown(host.close);
    final got = <bool>[];
    host.onMicMute = got.add;

    host.handleMessage({'t': 'mic_mute', 'on': true});
    expect(got, isEmpty);

    host.handleMessage({'t': 'hello', 'w': 360, 'h': 740, 'platform': 'android'});
    host.handleMessage({'t': 'mic_mute', 'on': false});
    host.handleMessage({'t': 'mic_mute', 'on': true});
    expect(got, [false, true]);

    host.handleMessage({'t': 'peer', 'up': false});
    host.handleMessage({'t': 'mic_mute', 'on': false});
    expect(got, [false, true]);
  });

  test('phone orders prior mic audio before mic_mute{on: true} and keeps streaming for VAD without orb energy', () {
    final r = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(r.dispose);
    final events = <String>[];
    r.onSendForTest = (m) => events.add('msg:${m['t']}:${m['on']}');
    r.onSendAudioForTest = (kind, samples) {
      expect(kind, RemoteProtocol.kindMic);
      events.add('audio:${samples.length}');
    };

    r.handleMessage({'t': 'hello'});

    final loud = Float32List(512)..fillRange(0, 512, 0.5);
    // Speech audio captured before tapping mute is sent first (and drives presence energy).
    r.handleMicForTest(loud);
    expect(r.presence.level, greaterThan(0));
    // Tapping mute sends mic_mute{on: true} strictly after prior audio and clears presence energy.
    r.toggleMicMute();
    expect(r.presence.level, 0);
    // Audio captured after tapping mute still travels strictly after mic_mute{on: true} for desktop
    // VAD-only polite listening, without pulsing the muted orb.
    r.handleMicForTest(loud);
    expect(r.presence.level, 0);
    // Unmuting resumes normal listening after mic_mute{on: false}.
    r.toggleMicMute();
    r.handleMicForTest(Float32List(256)..fillRange(0, 256, 0.5));
    expect(r.presence.level, greaterThan(0));

    expect(events, [
      'audio:512',
      'msg:mic_mute:true',
      'audio:512',
      'msg:mic_mute:false',
      'audio:256',
    ]);
  });

  test('PhoneHost pauseVoice/resumeVoice tracks paused state and RemoteAssistant forwards pause/resume', () async {
    final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 43, playRate: 24000, log: DisplayLog());
    addTearDown(host.close);

    host.handleMessage({'t': 'hello', 'w': 360, 'h': 740, 'platform': 'android'});
    host.sendVoice(Float32List(64));
    expect(host.playing, isTrue);
    expect(host.paused, isFalse);

    host.pauseVoice();
    expect(host.playing, isTrue);
    expect(host.paused, isTrue);

    host.resumeVoice();
    expect(host.playing, isTrue);
    expect(host.paused, isFalse);

    host.stopVoice();
    expect(host.playing, isFalse);
    expect(host.paused, isFalse);
  });

  test('phone mic_mute{on: true} flushes in-progress speech on the desktop Assistant', () async {
    final assistant = Assistant(models: ModelStore());
    addTearDown(assistant.dispose);
    final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 43, playRate: 24000, log: DisplayLog());
    addTearDown(host.close);

    final asked = <String>[];
    final flushDone = Completer<void>();
    var flushes = 0;
    assistant.askForTest = asked.add;
    assistant.flushListenerForTest = () {
      flushes++;
      return flushDone.future;
    };
    host.onMicMute = assistant.setMicMuted;

    host.handleMessage({'t': 'hello', 'w': 360, 'h': 740, 'platform': 'android'});
    assistant.handleHeardForTest(SpeechStarted());
    host.handleMessage({'t': 'mic_mute', 'on': true});

    expect(assistant.micMuted, isTrue);
    expect(flushes, 1);

    final now = DateTime.now();
    assistant.handleHeardForTest(Utterance('envía el correo', 1.1, now, now));
    flushDone.complete();
    await pumpEventQueue();

    expect(asked, ['envía el correo']);
    expect(assistant.micMuted, isTrue);
  });
}
