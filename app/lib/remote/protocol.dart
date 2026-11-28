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
/// JSON messages have a "t" field:
///   link → both:      peer {up}                       the encrypted session came up or went down
///   host → remote:    hello {rate}                    sent when the remote joins
///                     state {mode, activity, heard, jobs, workers, muted, wake, voice?}
///                                                     (wake: wake word mode is on now; voice
///                                                     {c, n}: how sure the last judged utterance
///                                                     was the owner's, 0..1, n its sequence)
///                     stop                            drop the queued voice (barge-in)
///                     reset                           clear the display (before a replay)
///                     tool {id?, name, args}          run a display tool; reply when id is set
///                                                     (name camera, args {facing: back|front}:
///                                                     take a photo with the phone's camera;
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
///                     pin_result {ok}                 whether set {voice_pin} changed the PIN
///                     partial {name, json}            streaming tool input (progressive show)
///                     cancel_partial
///                     settings {brain, workers, catalog, fast_unavailable, language, voice,
///                               wake_mode (off|on|auto), wake_timeout (minutes),
///                               voice_id (off|loading|enrolling|ready|failed), voice_samples,
///                               confirm_voice, voice_pin (a PIN is set),
///                               vault: {error, credentials: [{name, description, fields}]},
///                               webhooks?: {on, status, hooks: [{name, description, url}]}}
///                                                     the desktop's settings, when they change
///                                                     (field names only, never vault values)
///                     usage {providers: [{provider, read_at, windows: [{kind, used, resets_at?,
///                                         scope?, minutes?}]}]}
///                                                     the plan usage of the desktop's providers,
///                                                     when it changes (times: ms since epoch)
///   remote → host:    hello {w, h, platform, control?}
///                                                     logical screen size of the remote display;
///                                                     control: the phone control's setup
///                                                     {accessibility, screenshots, sdk}
///                     control {accessibility, ...}    that setup changed
///                     result {id, text, error?, png?, jpeg?}
///                                                     a display tool's result (png: base64); a
///                                                     camera photo as jpeg (base64, as the camera
///                                                     wrote it, EXIF orientation not applied)
///                     idle {n}                        voice queue drained after n voice frames
///                     event {text}                    a display action ("[display] ...")
///                     mute {on}                       the user muted or unmuted the phone mic
///                     vault {name, description, fields: [{name, value, secret}]}
///                                                     a credential typed in a vault form; the
///                                                     host saves it in its vault, never in the
///                                                     brain's conversation
///                     set {brain?, workers?, language?, voice?, wake_mode?, wake_timeout?,
///                          voice_reset?, confirm_voice?, voice_pin?: {current?, pin?}}
///                                                     the user changed settings on the phone
///                                                     (brain/workers: {model, effort, fast};
///                                                     language null: follow the OS;
///                                                     voice_reset true: learn the voice again;
///                                                     voice_pin: set the PIN, or remove it with
///                                                     no pin, answered with pin_result)
///                     vault_delete {name}             the user deleted a credential
class RemoteProtocol {
  static const kindMic = 1;
  static const kindVoice = 2;

  /// The relay Minerva uses unless MINERVA_RELAY says otherwise. Run your own with relay/.
  static const defaultRelay = 'wss://minerva.kidandcat.com';

  /// Pairing link encoded in the QR code the desktop shows.
  static String pairingLink(String relay, String key) =>
      'minerva://pair?r=${Uri.encodeQueryComponent(relay)}&k=${Uri.encodeQueryComponent(key)}';

  /// (relay, key) from a pairing link, or null.
  static (String, String)? parsePairingLink(String link) {
    final uri = Uri.tryParse(link.trim());
    if (uri == null || uri.scheme != 'minerva' || uri.host != 'pair') return null;
    final relay = uri.queryParameters['r'];
    final key = uri.queryParameters['k'];
    if (relay == null || key == null || key.length < 32) return null;
    if (!relay.startsWith('wss://') && !relay.startsWith('ws://')) return null;
    return (relay, key);
  }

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
