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

  test('phone sends prior mic audio before mic_mute{on: true} and drops subsequent mic audio while muted', () {
    final r = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(r.dispose);
    final events = <String>[];
    r.onSendForTest = (m) => events.add('msg:${m['t']}:${m['on']}');
    r.onSendAudioForTest = (kind, samples) {
      expect(kind, RemoteProtocol.kindMic);
      events.add('audio:${samples.length}');
    };

    r.handleMessage({'t': 'hello'});

    // Speech audio captured before tapping mute is sent first.
    r.handleMicForTest(Float32List(512));
    // Tapping mute sends mic_mute{on: true} strictly after the prior audio frames.
    r.toggleMicMute();
    // Audio captured after tapping mute is not sent.
    r.handleMicForTest(Float32List(512));
    // Unmuting resumes sending audio after mic_mute{on: false}.
    r.toggleMicMute();
    r.handleMicForTest(Float32List(256));

    expect(events, [
      'audio:512',
      'msg:mic_mute:true',
      'msg:mic_mute:false',
      'audio:256',
    ]);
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
