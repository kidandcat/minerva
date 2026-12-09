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
import '../voice/wake_word.dart';
import 'pairing.dart';
import 'phone_control.dart';
import 'protocol.dart';
import 'remote_link.dart';
import 'sent_projects.dart';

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

  /// The desktop replaced this phone's device key ([PhoneRekey]): the app saves [key], then
  /// reconnects with it once this told the desktop.
  Future<void> Function(String key)? onRekey;
  bool _rekeying = false;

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
  bool micMuted = false;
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
  String assistantName = defaultAssistantName;
  @override
  List<String> wakeAliases = WakeWord.defaultMinervaAliases;
  @override
  WakeMode wakeMode = defaultWakeMode;
  @override
  List<String> recentHeard = const [];
  @override
  ModelChoice brainModel = defaultBrainModel;
  @override
  ModelChoice workerModel = defaultWorkerModel;
  @override
  ModelChoice computerModel = defaultComputerModel;
  @override
  List<ModelChoice> brainFallbacks = const [];
  @override
  List<ModelChoice> workerFallbacks = const [];
  @override
  List<ModelChoice> computerFallbacks = const [];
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
  /// Wake word mode is on now on the desktop: the orb is blue.
  bool wakeActive = false;

  /// Automatic wake-word blue mode is active because the desktop heard another voice.
  @override
  bool foreignVoice = false;

  /// Captures outgoing protocol frames in tests.
  @visibleForTesting
  void Function(Map<String, Object?>)? onSendForTest;

  /// Captures outgoing audio frames in tests.
  @visibleForTesting
  void Function(int kind, Float32List samples)? onSendAudioForTest;

  void _send(Map<String, Object?> m) {
    onSendForTest?.call(m);
    link.send(m);
  }

  /// The PIN pad over the orb, while the desktop asks to confirm with the PIN (`confirm` tool).
  @override
  PinPrompt? pinPrompt;
  Completer<String?>? _pinEntry;
  int _pinSeq = 0;

  /// Bumped by every `confirm` and `confirm_cancel`: a fingerprint answer for an older one is old.
  int _confirmSeq = 0;


  /// The voice gauge's last sequence number from the desktop (null: none yet since it joined).
  int? _voiceN;
  int? _cueN;


  /// The plan usage of the desktop's providers, for the usage rings.
  final usage = SentUsage();

  /// The desktop's projects and workers, for the projects page (kept, if old, while it is away).
  final projects = SentProjects();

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
        if (onRekey != null) PhoneRekey.capability: true,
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
          wakeActive = false;
          foreignVoice = false;
          presence
            ..mode = PresenceMode.idle
            ..wake = false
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
        micMuted = m['mic_muted'] == true;
        presence.micMuted = micMuted;
        if ((muted || micMuted) && !audio.isPlaying) presence.reset();
        wakeActive = m['wake'] == true;
        presence.wake = wakeActive;
        foreignVoice = m.containsKey('foreign') ? m['foreign'] == true : (wakeActive && wakeMode == WakeMode.auto);
        // The orb's voice gauge, for each new utterance the desktop judged (not the one it had
        // when the phone joined).
        if (m['voice'] case {'c': final num c, 'n': final num n}) {
          if (_voiceN != null && n.toInt() != _voiceN) presence.showVoice(c.toDouble());
          _voiceN = n.toInt();
        }
        // The wake word cue: the orb flashes when the desktop heard "Minerva" (its beep comes
        // with the voice).
        if (m['cue'] case final num n) {
          if (_cueN != null && n.toInt() != _cueN) presence.cue();
          _cueN = n.toInt();
        }
        notifyListeners();
      case 'pause':
        unawaited(audio.pause());
        presence.reset();
      case 'resume':
        unawaited(audio.resume());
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
      case 'projects':
        projects.apply(m);
      case 'confirm_cancel':
        _cancelConfirm();
      case 'rekey':
        final key = m['key'];
        if (key is String && key.length >= 32 && onRekey != null && !_rekeying) unawaited(_rekey(key));
    }
  }

  Future<void> _rekey(String key) async {
    _rekeying = true;
    try {
      await onRekey!(key);
      link.send({'t': 'rekey_ok'});
    } catch (e) {
      _rekeying = false;
      debugPrint('could not save the new pairing key: $e');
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
    // A desktop from before there was a computer-use model sends neither.
    computerModel = ModelChoice.fromJson(m['computer']) ?? computerModel;
    computerFallbacks = fallbacksFromJson(m['computer_fallbacks']) ?? computerFallbacks;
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
    final prevName = assistantName;
    if (m['assistant_name'] is String) {
      assistantName = WakeWord.normalizeName(m['assistant_name'] as String);
      assistantNameSetting.value = assistantName;
    }
    if (m['wake_aliases'] is List) {
      wakeAliases = List.unmodifiable(
        WakeWord.normalizeAliases((m['wake_aliases'] as List).whereType<String>(), excludeName: assistantName),
      );
    } else if (assistantName != prevName) {
      wakeAliases = WakeWord.defaultAliasesFor(assistantName);
    }
    if (m['wake_mode'] is String) {
      wakeMode = WakeMode.values.where((v) => v.name == m['wake_mode']).firstOrNull ?? wakeMode;
      if (wakeMode != WakeMode.auto) foreignVoice = false;
    }
    if (m['recent_heard'] is List) {
      recentHeard = List.unmodifiable((m['recent_heard'] as List).whereType<String>());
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
  void setComputerModel(ModelChoice choice) {
    computerModel = choice;
    _set({'computer': choice.toJson()});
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
  void setComputerFallbacks(List<ModelChoice> fallbacks) {
    computerFallbacks = fallbacks;
    _set({'computer_fallbacks': [for (final f in fallbacks) f.toJson()]});
  }

  @override
  Future<void> setLanguage(String? code) async {
    languageSetting.value = validLanguage(code);
    _set({'language': languageSetting.value});
  }

  @override
  Future<void> setWakeIdentity({required String name, required List<String> aliases}) async {
    final nextName = WakeWord.normalizeName(name);
    final nextAliases = List<String>.unmodifiable(
      WakeWord.normalizeAliases(aliases, excludeName: nextName),
    );
    assistantName = nextName;
    wakeAliases = nextAliases;
    assistantNameSetting.value = nextName;
    _set({'assistant_name': nextName, 'wake_aliases': nextAliases});
  }

  @override
  void setWakeMode(WakeMode mode) {
    wakeMode = mode;
    _set({'wake_mode': mode.name});
  }

  @override
  void confirmOwner() {
    if (!_hostReady || !foreignVoice) return;
    _send({'t': 'confirm_owner'});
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

  /// The phone's mute is the desktop's (one microphone switch for both): a tap on the orb asks
  /// the host to flip it, and the state it pushes back confirms it.
  @override
  void toggleMicMute() {
    if (!_hostReady) return;
    micMuted = !micMuted;
    presence.micMuted = micMuted;
    if (micMuted && !audio.isPlaying) presence.reset();
    _send({'t': 'mic_mute', 'on': micMuted});
    notifyListeners();
  }

  @override
  void goHome() {
    display.callTool('clear', const {});
    // The desktop forgets the view too, or it would come back when the phone joins again.
    link.send({'t': 'home'});
  }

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
        const {'show', 'html', 'graph', 'form', 'video'}.contains(name) &&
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

  /// Feeds mic samples as if they came from the phone's microphone.
  @visibleForTesting
  void handleMicForTest(Float32List samples) => _onMic(samples);

  void _onMic(Float32List samples) {
    if (muted) return;
    if (!micMuted && !audio.isPlaying) presence.addAudio(samples, 16000);
    if (!_hostReady) return;
    // Keep sending echo-cancelled mic frames while micMuted so the desktop's VAD-only
    // listener can pause/wait politely without transcribing commands.
    onSendAudioForTest?.call(RemoteProtocol.kindMic, samples);
    link.sendAudio(RemoteProtocol.kindMic, samples);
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

  /// Opened as the phone's assistant: reconnect at once, so the mic streams to the desktop as
  /// soon as it says hello.
  void listenNow() => link.reconnectNow();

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
    projects.dispose();
    super.dispose();
  }
}
