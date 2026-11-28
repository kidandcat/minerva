import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, GlobalKey, Size, WidgetsBinding;

import '../app/assistant_ui.dart';
import '../app/settings.dart';
import '../audio/native_audio.dart';
import '../brain/fallback.dart';
import '../brain/models.dart';
import '../camera/phone_camera.dart';
import '../display/display.dart';
import '../display/display_runner.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../usage/usage.dart';
import '../voice/biometrics.dart';
import 'phone_control.dart';
import 'protocol.dart';
import 'remote_link.dart';

/// The phone side of Minerva: the mic, the speaker and the display of a desktop that does all
/// the processing (speech recognition, the brain, the voice). See [RemoteProtocol].
///
/// Its settings are the desktop's: shown as the desktop last sent them, and changed by asking it.
/// Most actions run on the desktop; the phone listens, speaks and shows, takes a photo when the
/// desktop's brain asks for one ([capturePhoto]), and lets the brain use the phone itself
/// ([PhoneControl], tools phone_*).
class RemoteAssistant extends ChangeNotifier implements AssistantUi, AssistantSettings {
  RemoteAssistant({required this.relay, required this.key});

  final String relay;
  final String key;

  final audio = NativeAudio();
  @override
  final display = DisplayController();
  @override
  final presence = PresenceSignal();
  @override
  final GlobalKey screenKey = GlobalKey(debugLabel: 'minerva-remote-screen');

  late final RemoteLink link = RemoteLink(relay: relay, key: key, role: 'remote');

  /// The brain's hands on this phone.
  final phoneControl = PhoneControl();

  /// The brain acted on the phone since Minerva was last in front, so the app may be behind the
  /// apps it used: a view it shows brings it back.
  bool _actedOnPhone = false;

  final _subs = <StreamSubscription<Object?>>[];

  /// The desktop is connected and has said hello.
  bool _hostReady = false;
  int? _playRate;
  bool _audioStarting = false;

  /// Voice frames received since the desktop's hello (reported back when the queue drains).
  int _received = 0;

  Size _size = Size.zero;

  @override
  bool get ready => _hostReady;
  @override
  String? error;
  @override
  bool muted = false;
  @override
  String activity = '';
  @override
  String lastHeard = '';
  @override
  int backgroundJobs = 0;

  // Settings, as the desktop last sent them.

  /// The desktop has sent its settings.
  bool settingsKnown = false;
  @override
  ModelChoice brainModel = defaultBrainModel;
  @override
  ModelChoice workerModel = defaultWorkerModel;
  @override
  List<ModelChoice> brainFallbacks = const [];
  @override
  List<ModelChoice> workerFallbacks = const [];
  @override
  ModelChoice activeBrainModel = defaultBrainModel;
  Map<BrainProvider, ProviderOut> _out = const {};
  @override
  ProviderOut? providerOut(BrainProvider provider) {
    final o = _out[provider];
    return o != null && o.until.isAfter(DateTime.now()) ? o : null;
  }

  final _catalogs = <BrainProvider, ModelCatalog>{};
  @override
  ModelCatalog? catalogFor(BrainProvider provider) => _catalogs[provider];
  @override
  Set<BrainProvider> unavailableProviders = {};
  @override
  String? fastUnavailable;
  @override
  int voice = defaultVoice;
  @override
  WakeMode wakeMode = WakeMode.off;
  @override
  int wakeTimeout = defaultWakeTimeout;
  @override
  bool wakeActive = false;
  @override
  VoiceIdState voiceId = VoiceIdState.off;
  @override
  int voiceSamples = 0;
  @override
  bool confirmVoice = false;
  @override
  bool hasVoicePin = false;

  /// The PIN pad over the orb, while the desktop asks to confirm with the PIN (`confirm` tool).
  @override
  PinPrompt? pinPrompt;
  Completer<String?>? _pinEntry;
  int _pinSeq = 0;

  /// Bumped by every `confirm` and `confirm_cancel`: a fingerprint answer for an older one is old.
  int _confirmSeq = 0;

  /// The desktop's answer to the PIN change in progress ([setVoicePin]).
  Completer<bool>? _pinChange;

  /// The voice gauge's last sequence number from the desktop (null: none yet since it joined).
  int? _voiceN;

  /// The desktop's saved credentials: names, descriptions and field names (never values).
  List<({String name, String description, List<String> fields})> credentials = const [];

  /// Why the desktop's vault can't be used, or null.
  String? vaultError;

  /// The desktop's webhooks (null when it does not run them), its status line, and whether they
  /// can be received.
  List<({String name, String description, String? url})>? webhooks;
  String webhooksStatus = '';
  bool webhooksOn = false;

  /// The plan usage of the desktop's providers, for the usage rings.
  final usage = SentUsage();

  @override
  String get linkNote {
    if (_hostReady) return '';
    final l = strings;
    if (link.lastError == 'replaced') return l.remoteReplaced;
    if (!link.online) return l.remoteConnecting;
    return l.remoteWaitingHost;
  }

  void start() {
    _subs
      ..add(link.messages.listen(_onMessage))
      ..add(link.audio.listen(_onAudio))
      ..add(audio.mic.listen(_onMic))
      ..add(audio.output.listen((o) => presence.addAudio(o.$1, o.$2)))
      ..add(audio.idle.listen((_) => link.send({'t': 'idle', 'n': _received})))
      ..add(display.userEvents.listen((text) => link.send({'t': 'event', 'text': text})))
      // Typed credentials go to the desktop's vault, over the encrypted link only.
      ..add(display.vaultSubmissions.listen((v) => link.send({'t': 'vault', ...v.toJson()})));
    link.addListener(notifyListeners);
    link.start();
    presence.mode = PresenceMode.idle;
    unawaited(phoneControl.refresh());
  }

  /// The size of the display area changed (first layout, rotation).
  void setDisplaySize(Size size) {
    if (size == _size || size.isEmpty) return;
    _size = size;
    if (link.peerUp) _hello();
  }

  void _hello() => link.send({
        't': 'hello',
        'w': _size.width.round(),
        'h': _size.height.round(),
        'platform': Platform.operatingSystem,
        if (PhoneControl.supported) 'control': phoneControl.status,
      });

  void _onMessage(Map<String, dynamic> m) {
    switch (m['t']) {
      case 'peer':
        if (m['up'] == true) {
          _hello();
        } else {
          _hostReady = false;
          _voiceN = null;
          _cancelConfirm();
          unawaited(audio.stop());
          display.cancelPartial();
          presence
            ..mode = PresenceMode.idle
            ..workers = const [];
          activity = '';
          notifyListeners();
        }
      case 'hello':
        _received = 0;
        _hostReady = true;
        final rate = (m['rate'] as num?)?.toInt();
        if (rate != null && rate != _playRate) unawaited(_startAudio(rate));
        notifyListeners();
      case 'state':
        final mode = m['mode'];
        final next = PresenceMode.values.where((v) => v.name == mode).firstOrNull;
        if (next != null && presence.mode != next) presence.mode = next;
        activity = '${m['activity'] ?? ''}';
        lastHeard = '${m['heard'] ?? ''}';
        backgroundJobs = (m['jobs'] as num?)?.toInt() ?? 0;
        presence.workers = [for (final id in m['workers'] as List? ?? const []) (id as num).toInt()];
        muted = m['muted'] == true;
        presence.muted = muted;
        wakeActive = m['wake'] == true;
        presence.wake = wakeActive;
        // The orb's voice gauge, for each new utterance the desktop judged (not the one it had
        // when the phone joined).
        if (m['voice'] case {'c': final num c, 'n': final num n}) {
          if (_voiceN != null && n.toInt() != _voiceN) presence.showVoice(c.toDouble());
          _voiceN = n.toInt();
        }
        if (_unmuteOnState) {
          _unmuteOnState = false;
          if (muted) return toggleMute();
        }
        notifyListeners();
      case 'stop':
        unawaited(audio.stop());
      case 'reset':
        display.reset();
      case 'tool':
        unawaited(_runTool(m));
      case 'partial':
        display.streamPartial('${m['name']}', '${m['json']}');
      case 'cancel_partial':
        display.cancelPartial();
      case 'settings':
        _applySettings(m);
      case 'usage':
        usage.apply(m['providers']);
      case 'confirm_cancel':
        _cancelConfirm();
      case 'pin_result':
        final c = _pinChange;
        _pinChange = null;
        if (c != null && !c.isCompleted) c.complete(m['ok'] == true);
    }
  }

  /// A message from the desktop, as if it came over the link.
  @visibleForTesting
  void handleMessage(Map<String, dynamic> m) => _onMessage(m);

  /// The desktop's settings message (see [RemoteProtocol]).
  void _applySettings(Map<String, dynamic> m) {
    settingsKnown = true;
    brainModel = ModelChoice.fromJson(m['brain']) ?? brainModel;
    workerModel = ModelChoice.fromJson(m['workers']) ?? workerModel;
    brainFallbacks = fallbacksFromJson(m['brain_fallbacks']) ?? brainFallbacks;
    workerFallbacks = fallbacksFromJson(m['worker_fallbacks']) ?? workerFallbacks;
    // A desktop from before there were backups runs on the conversation's model.
    activeBrainModel = ModelChoice.fromJson(m['active_brain']) ?? brainModel;
    final limits = m['limits'] is Map ? m['limits'] as Map : const {};
    _out = {
      for (final p in BrainProvider.values)
        if (limits[p.name] case {'until': final int until, 'reason': final String reason})
          p: (
            until: DateTime.fromMillisecondsSinceEpoch(until),
            reason: LimitReason.values.where((r) => r.name == reason).firstOrNull ?? LimitReason.usage,
          ),
    };
    // Each provider's models; a desktop from before there was a choice sends Claude's alone.
    final catalogs = m['catalogs'] is Map ? m['catalogs'] as Map : {'claude': m['catalog']};
    final unavailable = m['unavailable'] is List ? m['unavailable'] as List : const [];
    for (final p in BrainProvider.values) {
      final c = ModelCatalog.fromJson(catalogs[p.name], p);
      if (c != null) _catalogs[p] = c;
    }
    unavailableProviders = {
      for (final p in BrainProvider.values)
        if (unavailable.contains(p.name)) p,
    };
    fastUnavailable = m['fast_unavailable'] as String?;
    // The phone's screens follow the desktop's language too.
    languageSetting.value = validLanguage(m['language'] as String?);
    voice = validVoice((m['voice'] as num?)?.toInt()) ?? voice;
    wakeMode = WakeMode.values.where((w) => w.name == m['wake_mode']).firstOrNull ?? wakeMode;
    wakeTimeout = (m['wake_timeout'] as num?)?.toInt() ?? wakeTimeout;
    voiceId = VoiceIdState.values.where((v) => v.name == m['voice_id']).firstOrNull ?? voiceId;
    voiceSamples = (m['voice_samples'] as num?)?.toInt() ?? voiceSamples;
    confirmVoice = m['confirm_voice'] == true;
    hasVoicePin = m['voice_pin'] == true;
    final vault = m['vault'] is Map ? m['vault'] as Map : const {};
    vaultError = vault['error'] as String?;
    credentials = [
      for (final c in vault['credentials'] as List? ?? const [])
        if (c is Map && c['name'] is String)
          (
            name: c['name'] as String,
            description: '${c['description'] ?? ''}',
            fields: [for (final f in c['fields'] as List? ?? const []) '$f'],
          ),
    ];
    final hooks = m['webhooks'];
    if (hooks is Map) {
      webhooksOn = hooks['on'] == true;
      webhooksStatus = '${hooks['status'] ?? ''}';
      webhooks = [
        for (final h in hooks['hooks'] as List? ?? const [])
          if (h is Map && h['name'] is String)
            (name: h['name'] as String, description: '${h['description'] ?? ''}', url: h['url'] as String?),
      ];
    } else {
      webhooks = null;
    }
    notifyListeners();
  }

  /// Asks the desktop to change settings; shown at once, then as the desktop confirms them.
  void _set(Map<String, Object?> change) {
    link.send({'t': 'set', ...change});
    notifyListeners();
  }

  @override
  void setBrainModel(ModelChoice choice) {
    brainModel = choice;
    _set({'brain': choice.toJson()});
  }

  @override
  void setWorkerModel(ModelChoice choice) {
    workerModel = choice;
    _set({'workers': choice.toJson()});
  }

  @override
  void setBrainFallbacks(List<ModelChoice> fallbacks) {
    brainFallbacks = fallbacks;
    _set({'brain_fallbacks': [for (final f in fallbacks) f.toJson()]});
  }

  @override
  void setWorkerFallbacks(List<ModelChoice> fallbacks) {
    workerFallbacks = fallbacks;
    _set({'worker_fallbacks': [for (final f in fallbacks) f.toJson()]});
  }

  @override
  Future<void> setLanguage(String? code) async {
    languageSetting.value = validLanguage(code);
    _set({'language': languageSetting.value});
  }

  @override
  void setVoice(int voice) {
    final v = validVoice(voice);
    if (v == null) return;
    this.voice = v;
    _set({'voice': v});
  }

  @override
  void setWakeMode(WakeMode mode) {
    wakeMode = mode;
    _set({'wake_mode': mode.name});
  }

  @override
  void setWakeTimeout(int minutes) {
    wakeTimeout = minutes;
    _set({'wake_timeout': minutes});
  }

  @override
  void resetVoiceProfile() => _set({'voice_reset': true});

  @override
  void setConfirmVoice(bool on) {
    confirmVoice = on;
    _set({'confirm_voice': on});
  }

  /// The desktop checks the current PIN and keeps the new one's hash (over the encrypted link;
  /// the phone keeps nothing).
  @override
  Future<bool> setVoicePin({String? current, String? pin}) async {
    if (!_hostReady) return false;
    final c = _pinChange = Completer<bool>();
    link.send({
      't': 'set',
      'voice_pin': {'current': ?current, 'pin': ?pin},
    });
    return c.future.timeout(const Duration(seconds: 15), onTimeout: () => false);
  }

  /// Asks for the phone's fingerprint (replaced in tests).
  @visibleForTesting
  Future<AuthResult> Function({required String title, required String reason, String? fallback, required String cancel})
      authenticate = Biometrics.authenticate;

  /// The result of the `confirm` tool: the desktop was not sure an order was the owner's voice.
  /// The phone's fingerprint first (unless a PIN typed here was wrong), else the PIN pad when the
  /// desktop has a PIN (it checks it).
  @visibleForTesting
  Future<Map<String, Object?>> confirmResult(Map<String, dynamic> args) async {
    final seq = ++_confirmSeq;
    final hasPin = args['pin'] == true;
    final wrong = args['wrong'] == true;
    if (!wrong) {
      final l = strings;
      final r = await authenticate(
        title: l.confirmIdentityTitle,
        reason: l.confirmIdentityReason,
        fallback: hasPin ? l.confirmUsePin : null,
        cancel: l.cancel,
      );
      if (seq != _confirmSeq) return {'text': 'cancel'};
      if (r == AuthResult.ok) return {'text': 'ok'};
      if (r == AuthResult.cancel || r == AuthResult.failed) return {'text': 'cancel'};
    }
    if (!hasPin) return {'text': 'none'};
    _endPinEntry(null);
    final entry = _pinEntry = Completer<String?>();
    pinPrompt = PinPrompt(seq: ++_pinSeq, wrong: wrong);
    notifyListeners();
    final pin = await entry.future;
    return pin == null || seq != _confirmSeq ? {'text': 'cancel'} : {'text': 'pin', 'pin': pin};
  }

  @override
  void submitPin(String pin) => _endPinEntry(pin);

  @override
  void cancelPin() => _endPinEntry(null);

  void _endPinEntry(String? pin) {
    final e = _pinEntry;
    _pinEntry = null;
    if (pinPrompt != null) {
      pinPrompt = null;
      notifyListeners();
    }
    if (e != null && !e.isCompleted) e.complete(pin);
  }

  /// The desktop gave up on the confirmation (timed out) or left.
  void _cancelConfirm() {
    _confirmSeq++;
    unawaited(Biometrics.cancel());
    _endPinEntry(null);
  }

  /// Deletes one of the desktop's credentials.
  void deleteCredential(String name) {
    credentials = [for (final c in credentials) if (c.name != name) c];
    link.send({'t': 'vault_delete', 'name': name});
    notifyListeners();
  }

  Future<void> _startAudio(int rate) async {
    if (_audioStarting) return;
    _audioStarting = true;
    try {
      final format = await audio.start(playRate: rate);
      _playRate = rate;
      error = null;
      debugPrint('remote audio: $format');
    } catch (e) {
      error = strings.micFailed('$e');
      debugPrint('remote audio start failed: $e');
    } finally {
      _audioStarting = false;
      notifyListeners();
    }
  }

  /// Takes the photos the desktop's `camera` tool asks for (replaced in tests).
  @visibleForTesting
  Future<Uint8List> Function({bool front}) capturePhoto = PhoneCamera.capture;

  /// The result of the `camera` tool: the photo as base64 JPEG, or the error.
  @visibleForTesting
  Future<Map<String, Object?>> photoResult(Map<String, dynamic> args) async {
    try {
      final jpeg = await capturePhoto(front: args['facing'] == 'front');
      return {'text': 'photo', 'jpeg': base64Encode(jpeg)};
    } catch (e) {
      return {'text': 'error: $e', 'error': true};
    }
  }

  Future<void> _runTool(Map<String, dynamic> m) async {
    final id = m['id'];
    final name = '${m['name']}';
    final args = (m['args'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
    if (name == 'confirm') {
      if (id != null) link.send({'t': 'result', 'id': id, ...await confirmResult(args)});
      return;
    }
    if (name == 'camera') {
      // Never replayed: a photo is taken only when asked for.
      if (id != null) link.send({'t': 'result', 'id': id, ...await photoResult(args)});
      return;
    }
    if (name.startsWith('phone_')) {
      if (id == null) return;
      if (const {'phone_click', 'phone_type', 'phone_key', 'phone_scroll', 'phone_swipe', 'phone_open'}.contains(name)) {
        _actedOnPhone = true;
      }
      final (text, error, png) = await phoneControl.run(name, args);
      link.send({'t': 'result', 'id': id, 'text': text, 'error': error, if (png != null) 'png': base64Encode(png)});
      return;
    }
    // A view the brain shows after it used other apps on the phone: bring Minerva back to show it
    // (not when the user left the app on their own).
    if (id != null &&
        _actedOnPhone &&
        const {'show', 'html', 'form', 'video'}.contains(name) &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      _actedOnPhone = false;
      await phoneControl.front();
    }
    if (name == 'snapshot') {
      final shot = await DisplayRunner.capture(screenKey);
      if (id == null) return;
      if (shot == null) {
        link.send({'t': 'result', 'id': id, 'text': 'error: display not ready', 'error': true});
        return;
      }
      final (png, size) = shot;
      link.send({
        't': 'result',
        'id': id,
        'text': 'Minerva display on the phone, ${size.width.round()}×${size.height.round()} logical px',
        'png': base64Encode(png),
      });
      return;
    }
    // Replayed calls (no id) skip the layout wait: they only rebuild the display.
    final text = id == null ? display.callTool(name, args) : await DisplayRunner.run(display, name, args);
    if (id != null) {
      link.send({'t': 'result', 'id': id, 'text': text, 'error': text.startsWith('error:')});
    }
  }

  void _onAudio((int, Float32List) a) {
    if (a.$1 != RemoteProtocol.kindVoice || !_hostReady) return;
    _received++;
    unawaited(audio.play(a.$2));
  }

  void _onMic(Float32List samples) {
    if (!audio.isPlaying) presence.addAudio(samples, 16000);
    if (muted || !_hostReady) return;
    link.sendAudio(RemoteProtocol.kindMic, samples);
  }

  @override
  void toggleMute() {
    muted = !muted;
    presence.muted = muted;
    link.send({'t': 'mute', 'on': muted});
    notifyListeners();
  }

  /// Back in the foreground: reconnect at once instead of waiting for the next retry, and tell the
  /// desktop when the phone control's setup changed (the user may come back from its settings).
  void resumed() {
    link.reconnectNow();
    _actedOnPhone = false;
    unawaited(refreshControl());
  }

  /// Reads the phone control's setup again, and sends it to the desktop when it changed.
  Future<void> refreshControl() async {
    if (await phoneControl.refresh() && _hostReady) link.send({'t': 'control', ...phoneControl.status});
  }

  /// Opened as the phone's assistant: unmute and reconnect at once, so the mic streams to the
  /// desktop as soon as it says hello.
  void listenNow() {
    if (!_hostReady) _unmuteOnState = true;
    if (muted) toggleMute();
    link.reconnectNow();
  }

  /// [listenNow] ran before the desktop was there: unmute once it tells its state.
  bool _unmuteOnState = false;

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    link.removeListener(notifyListeners);
    unawaited(link.close());
    unawaited(audio.stop());
    phoneControl.dispose();
    presence.dispose();
    display.dispose();
    usage.dispose();
    super.dispose();
  }
}
