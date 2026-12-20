import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// The wire protocol between Minerva on the desktop (the host, which does all the processing)
/// and its phone remote, through the relay (relay/main.go). Everything below travels end-to-end
/// encrypted (see secure_channel.dart); the relay only sees the handshake and its own notices.
///
/// Binary frames: one type byte, then 16-bit little-endian mono PCM.
///   [kindMic]  remote → host: echo-cancelled mic audio, 16 kHz.
///   [kindVoice] host → remote: the assistant's voice, at the rate given in the host's hello.
///
/// Pairing happens in a room of its own, with a one-time key; see pairing.dart.
///
/// JSON messages have a "t" field:
///   link → both:      peer {up}                       the encrypted session came up or went down
///   host → remote:    hello {rate}                    sent when the remote joins
///                     state {mode, activity, heard, jobs, workers, muted, mic_muted?, wake, foreign?, can_cancel?, proactive_generating?, proactive_generating_project?, active_project_view?, voice?}
///                                                     (muted: nobody can hear the Mac; mic_muted:
///                                                     only the mic is muted while Minerva still speaks; wake:
///                                                     wake word mode is on now; foreign: automatic wake-word
///                                                     blue mode is active due to another voice; voice
///                                                     {c, n}: how sure the last judged utterance
///                                                     was the owner's, 0..1, n its sequence)
///                     pause                           pause queued voice without dropping it (mic-muted barge-in)
///                     resume                          resume voice paused by pause
///                     stop {barge_in?}                drop the queued voice (barge_in: true on user speech)
///                     reset                           clear the display (before a replay)
///                     tool {id?, name, args}          run a display tool; reply when id is set
///                                                     (name camera, args {facing: back|front}:
///                                                     take a photo with the phone's camera;
///                                                     name phone_contacts, args {query?, limit?}:
///                                                     read/search the Android phone's contacts;
///                                                     phone_* tools act on the phone itself;
///                                                     name confirm, args {pin, wrong}: confirm
///                                                     an order is the owner's with the phone's
///                                                     fingerprint, or the PIN when pin is true
///                                                     (wrong: the PIN typed before was wrong,
///                                                     ask it again); result text ok | cancel |
///                                                     none (no way to confirm) | pin, with
///                                                     pin {pin} the PIN typed, checked on the
///                                                     host)
///                     confirm_cancel                  give up on the confirm in progress
///                     partial {name, json}            streaming tool input (progressive show)
///                     cancel_partial
///                     settings {brain, workers, computer, brain_fallbacks, worker_fallbacks,
///                               computer_fallbacks, active_brain, limits, catalogs, catalog,
///                               unavailable, fast_unavailable, language, voice, assistant_name,
///                               wake_aliases, wake_mode, recent_heard, telegram_proactive}
///                                                     the desktop's settings, when they change
///                     usage {providers: [{provider, read_at, windows: [{kind, used, resets_at?,
///                                         scope?, minutes?}]}]}
///                                                     the plan usage of the desktop's providers,
///                                                     when it changes (times: ms since epoch)
///                     projects {projects: [{name, summary, status, status_at?, stats?, icon?,
///                                           todos?: [{id, text, created_at}], modified, worker?,
///                                           running?: [worker]}],
///                               workers: [worker],
///                               todos?: [{id, text, created_at}],
///                               proposals?: [{id, title, project, why, created_at}]}
///                                                     the desktop's projects board, when it
///                                                     changes: its projects with their one-line
///                                                     status, latest worker and running ones, and
///                                                     the ad-hoc workers running or finished
///                                                     recently; worker {id, title, status,
///                                                     started, finished?, model?, project?,
///                                                     progress?, result?, computer?} (result: its
///                                                     first line; times: ms since epoch; see
///                                                     sent_projects.dart). A phone from before
///                                                     ignores it
///   remote → host:    hello {w, h, platform, control?, rekey?}
///                                                     logical screen size of the remote display;
///                                                     control: the phone control's setup
///                                                     {accessibility, screenshots, sdk}; rekey:
///                                                     it can take a new device key (rekey {key},
///                                                     answered rekey_ok, see pairing.dart)
///                     control {accessibility, ...}    that setup changed
///                     result {id, text, error?, png?, jpeg?, contacts?, total?, truncated?}
///                                                     a display tool's result (png: base64); a
///                                                     camera photo as jpeg (base64, as the camera
///                                                     wrote it, EXIF orientation not applied);
///                                                     phone_contacts entries
///                     idle {n}                        voice queue drained after n voice frames
///                     event {text}                    a display action ("[display] ...")
///                     home                            the user tapped the home button: the view
///                                                     was cleared on the phone, the host forgets
///                                                     it too (as with the clear tool)
///                     vault {name, description, fields: [{name, value, secret}]}
///                                                     a credential typed in a vault form; the
///                                                     host saves it in its vault, never in the
///                                                     brain's conversation
///                     confirm_owner                   owner tapped the blue-mode fingerprint button
///                                                     (triggers host `confirm` flow and exits blue mode)
///                     cancel_listening                user tapped the red cancel button: exits blue mode
///                                                     and discards any in-progress capture or turn
///                     mic_mute {on}                   the user tapped the orb on the phone: mutes or
///                                                     unmutes the microphone (the desktop's space-bar
///                                                     mute; it also gates the phone's mic)
///                     todo_done {id, done?}           the user toggled a to-do checkbox on the phone
///                     proactive_launch {id}           the user tapped Launch on a proactive card on the phone
///                     proactive_dismiss {id}          the user dismissed a proactive card on the phone
///                     proactive_trigger {project?}    the user tapped a lightbulb button to generate proactive proposals now (globally, or exclusively for project when set)
///                     project_view_open {id}          the user tapped a pending project view row on the phone
///                     project_view_dismiss {id}       the user dismissed a pending project view on the phone
///                     set {brain?, workers?, computer?, brain_fallbacks?, worker_fallbacks?,
///                          computer_fallbacks?, language?, voice?, assistant_name?, wake_aliases?,
///                          wake_mode?, telegram_proactive?}
///                                                     the user changed settings on the phone
///                                                     (brain/workers/computer: {model, effort, fast};
///                                                     language null: follow the OS)
class RemoteProtocol {
  static const kindMic = 1;
  static const kindVoice = 2;

  /// The relay Minerva uses unless MINERVA_RELAY says otherwise. Run your own with relay/.
  static const defaultRelay = 'wss://minerva.kidandcat.com';

  /// Pairing link encoded in the QR code the desktop shows. [once]: a one-time key for the
  /// pairing room (see pairing.dart), not the key of the room the devices use afterwards.
  static String pairingLink(String relay, String key, {bool once = false}) =>
      'minerva://pair?r=${Uri.encodeQueryComponent(relay)}&k=${Uri.encodeQueryComponent(key)}${once ? '&o=1' : ''}';

  /// Plain `ws://` relays (the room token would travel in clear) only in debug builds.
  static const allowInsecureRelay = !bool.fromEnvironment('dart.vm.product');

  /// The relay, the key and whether it is a one-time pairing key, from a pairing link; or null.
  static ({String relay, String key, bool once})? parsePairingLink(String link) {
    final uri = Uri.tryParse(link.trim());
    if (uri == null || uri.scheme != 'minerva' || uri.host != 'pair') return null;
    final relay = uri.queryParameters['r'];
    final key = uri.queryParameters['k'];
    if (relay == null || key == null || key.length < 32 || key.length > 128) return null;
    final relayUri = Uri.tryParse(relay);
    if (relayUri == null || relayUri.host.isEmpty) return null;
    if (relayUri.scheme != 'wss' && !(relayUri.scheme == 'ws' && allowInsecureRelay)) return null;
    return (relay: relay, key: key, once: uri.queryParameters['o'] == '1');
  }

  /// The host part of a relay URL, for the user to read.
  static String relayHost(String relay) => Uri.tryParse(relay)?.host ?? relay;

  static bool isDefaultRelay(String relay) => relayHost(relay) == relayHost(defaultRelay);

  /// A new random pairing key (256 bits, base64url).
  static String newKey() {
    final r = math.Random.secure();
    return base64Url.encode(List<int>.generate(32, (_) => r.nextInt(256))).replaceAll('=', '');
  }

  static Uri socketUri(String relay, String role) => Uri.parse('$relay/ws?role=$role');

  /// Float samples in [-1, 1] → a binary frame of [kind] + PCM16 LE.
  static Uint8List encodeAudio(int kind, Float32List samples) {
    final out = Uint8List(1 + samples.length * 2);
    out[0] = kind;
    final pcm = ByteData.sublistView(out, 1);
    for (var i = 0; i < samples.length; i++) {
      final s = (samples[i].clamp(-1.0, 1.0) * 32767).round();
      pcm.setInt16(i * 2, s, Endian.little);
    }
    return out;
  }

  /// The samples of a binary audio frame (without the kind byte).
  static Float32List decodeAudio(Uint8List frame) {
    final n = (frame.length - 1) ~/ 2;
    final pcm = ByteData.sublistView(frame, 1);
    final out = Float32List(n);
    for (var i = 0; i < n; i++) {
      out[i] = pcm.getInt16(i * 2, Endian.little) / 32768.0;
    }
    return out;
  }
}
