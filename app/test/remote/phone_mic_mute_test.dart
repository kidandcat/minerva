import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/remote_assistant.dart';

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
}
