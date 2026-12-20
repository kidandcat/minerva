import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, GlobalKey, Size, WidgetsBinding;

import '../app/assistant_ui.dart';
import '../app/settings.dart';
import 'audio_floor.dart';
import '../brain/fallback.dart';
import '../brain/models.dart';
import '../camera/phone_camera.dart';
import '../contacts/phone_contacts.dart';
import '../display/display.dart';
import '../display/display_runner.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../store/store.dart';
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
  RemoteAssistant({
    required this.relay,
    required this.key,
    AudioFloor? floor,
    String? hostId,
    this.syncGlobalSettings = true,
  })  : _floor = floor ?? AudioFloor(postSpeechGuard: Duration.zero),
        _ownsFloor = floor == null,
        _floorId = hostId ?? key {
    _floor.register(
      _floorId,
      onMic: _onMic,
      onOutput: (samples, rate) => presence.addAudio(samples, rate),
      onIdle: () => _send({'t': 'idle', 'n': _received}),
      onError: (err) {
        error = err == null ? null : strings.micFailed(err);
        notifyListeners();
      },
      onMuteMic: _onForceMicMute,
    );
    _floor.addListener(_onFloorChange);
    projects.addListener(_syncProposals);
  }

  final String relay;
  final String key;
  final AudioFloor _floor;
  final bool _ownsFloor;
  final String _floorId;

  /// Whether this host's language and assistant name update the app-wide setting notifiers
  /// (true for a single host or the primary host; false for secondary hosts in multi-Minerva mode).
  bool syncGlobalSettings;

  /// The shared (or private) audio floor coordinating playback and mic routing.
  AudioFloor get floor => _floor;

  /// Whether this Minerva currently holds the phone's loudspeaker.
  bool get isSpeaking => _floor.isSpeaking(_floorId);

  /// Whether this Minerva has voice queued waiting for another Minerva to finish speaking.
  bool get isQueuedToSpeak => _floor.isQueued(_floorId);

  /// Whether another connected Minerva currently holds the speaker floor (mic is held from this one).
  bool get isPeerSpeaking => _floor.isPeerSpeakingFor(_floorId);

  void _onFloorChange() {
    if ((isPeerSpeaking || _floor.isPaused(_floorId)) && !isSpeaking) presence.reset();
    notifyListeners();
  }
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

  /// Called when a live full-screen display view (`show`/`html`/`graph`/`form`/`video`) or
  /// interactive identity confirmation arrives so an active assistant overlay can expand to the
  /// full Minerva app.
  Future<void> Function()? onNeedFullScreenDisplay;

  /// Called when a `phone_*` accessibility tool starts so an active assistant overlay can hide
  /// out of the way while keeping the voice session alive.
  Future<void> Function()? onPhoneToolStart;

  /// The brain acted on the phone since Minerva was last in front, so the app may be behind the
  /// apps it used: a view it shows brings it back.
  bool _actedOnPhone = false;

  /// Last playback sample rate sent by the desktop in `hello`, so audio can restart after suspend.
  int? _lastPlayRate;

  /// Pending unmute requested by an explicit assistant invocation before the host sent its state.
  bool _unmuteOnNextState = false;

  final _subs = <StreamSubscription<Object?>>[];

  /// The desktop is connected and has said hello.
  bool _hostReady = false;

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
  @override
  int voice = defaultVoice;
  @override
  bool telegramProactive = true;
  /// Whether wake-word (blue) mode is active right now, as reported by the desktop.
  bool wakeActive = false;

  /// Whether this host is connected and actively listening to the phone microphone.
  bool get isListening => _hostReady && !micMuted && !muted;

  void _syncListening({bool claimExclusive = false}) {
    _floor.setListening(_floorId, isListening, claimExclusive: claimExclusive);
  }

  void _onForceMicMute() {
    if (micMuted) return;
    micMuted = true;
    presence.micMuted = true;
    if (!isSpeaking) presence.reset();
    if (_hostReady) _send({'t': 'mic_mute', 'on': true});
    notifyListeners();
  }

  /// Automatic wake-word blue mode is active because the desktop heard another voice.
  @override
  bool foreignVoice = false;

  bool _hostCanCancel = false;

  @override
  bool get canCancelListening =>
      foreignVoice ||
      _hostCanCancel ||
      presence.mode == PresenceMode.thinking ||
      presence.mode == PresenceMode.speaking;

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
          _floor.stop(_floorId);
          display.cancelPartial();
          wakeActive = false;
          foreignVoice = false;
          _hostCanCancel = false;
          _proactiveTriggerAckTimer?.cancel();
          _proactiveTriggerAckTimer = null;
          _generatingProactiveProject.value = null;
          _generatingProactive.value = false;
          _activeProjectViewId = null;
          presence
            ..mode = PresenceMode.idle
            ..wake = false
            ..workers = const [];
          activity = '';
          _syncListening();
          notifyListeners();
        }
      case 'hello':
        _received = 0;
        _hostReady = true;
        final rate = (m['rate'] as num?)?.toInt();
        if (rate != null) {
          _lastPlayRate = rate;
          unawaited(_floor.ensureStarted(_floorId, rate));
        }
        _syncListening(claimExclusive: _unmuteOnNextState);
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
        var claimExclusive = false;
        micMuted = m['mic_muted'] == true;
        if (_unmuteOnNextState) {
          _unmuteOnNextState = false;
          claimExclusive = true;
          if (micMuted) {
            micMuted = false;
            _syncListening(claimExclusive: true);
            _send({'t': 'mic_mute', 'on': false});
          }
        }
        presence.micMuted = micMuted;
        if ((muted || micMuted) && !isSpeaking) presence.reset();
        wakeActive = m['wake'] == true;
        foreignVoice = m.containsKey('foreign')
            ? m['foreign'] == true
            : (wakeActive && wakeMode == WakeMode.auto);
        _hostCanCancel = m['can_cancel'] == true;
        if (m.containsKey('proactive_generating')) {
          _proactiveTriggerAckTimer?.cancel();
          _proactiveTriggerAckTimer = null;
          final generating = m['proactive_generating'] == true;
          if (!generating) {
            _generatingProactiveProject.value = null;
          } else if (m.containsKey('proactive_generating_project')) {
            final raw = m['proactive_generating_project'];
            _generatingProactiveProject.value =
                raw is String && raw.trim().isNotEmpty ? raw.trim() : null;
          }
          _generatingProactive.value = generating;
        }
        if (m.containsKey('active_project_view')) {
          final rawId = m['active_project_view'];
          _activeProjectViewId = rawId is num ? rawId.toInt() : null;
        }
        _syncListening(claimExclusive: claimExclusive);
        presence.wake = wakeActive;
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
        _floor.pause(_floorId);
        presence.reset();
      case 'resume':
        _floor.resume(_floorId);
      case 'stop':
        _floor.stop(_floorId, bargeIn: m['barge_in'] == true);
      case 'reset':
        _activeProjectViewId = null;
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
    // The phone's screens follow the primary desktop's language too.
    if (syncGlobalSettings) languageSetting.value = validLanguage(m['language'] as String?);
    voice = validVoice((m['voice'] as num?)?.toInt()) ?? voice;
    final prevName = assistantName;
    if (m['assistant_name'] is String) {
      assistantName = WakeWord.normalizeName(m['assistant_name'] as String);
      if (syncGlobalSettings) assistantNameSetting.value = assistantName;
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
    if (m['telegram_proactive'] is bool) {
      telegramProactive = m['telegram_proactive'] as bool;
    }
    notifyListeners();
  }

  /// Asks the desktop to change settings; shown at once, then as the desktop confirms them.
  void _set(Map<String, Object?> change) {
    _send({'t': 'set', ...change});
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
    final valid = validLanguage(code);
    if (syncGlobalSettings) languageSetting.value = valid;
    _set({'language': valid});
  }

  @override
  void setVoice(int voice) {
    final v = validVoice(voice);
    if (v == null) return;
    this.voice = v;
    _set({'voice': v});
  }

  @override
  Future<void> setWakeIdentity({required String name, required List<String> aliases}) async {
    final nextName = WakeWord.normalizeName(name);
    final nextAliases = List<String>.unmodifiable(
      WakeWord.normalizeAliases(aliases, excludeName: nextName),
    );
    assistantName = nextName;
    wakeAliases = nextAliases;
    if (syncGlobalSettings) assistantNameSetting.value = nextName;
    _set({'assistant_name': nextName, 'wake_aliases': nextAliases});
  }

  @override
  void setWakeMode(WakeMode mode) {
    wakeMode = mode;
    _set({'wake_mode': mode.name});
  }

  @override
  void setTelegramProactive(bool enabled) {
    if (telegramProactive == enabled) return;
    telegramProactive = enabled;
    _set({'telegram_proactive': enabled});
  }

  @override
  void confirmOwner() {
    if (!_hostReady || !foreignVoice) return;
    _send({'t': 'confirm_owner'});
  }

  @override
  void cancelListening() {
    if (!_hostReady) return;
    _send({'t': 'cancel_listening'});
    if (foreignVoice || _hostCanCancel) {
      foreignVoice = false;
      _hostCanCancel = false;
      if (wakeMode == WakeMode.auto) wakeActive = false;
      presence.wake = wakeActive;
      notifyListeners();
    }
  }

  final _pendingProposals = ValueNotifier<List<ProactiveProposal>>(const []);

  @override
  ValueListenable<List<ProactiveProposal>> get pendingProposals => _pendingProposals;

  void _syncProposals() {
    _pendingProposals.value = List<ProactiveProposal>.unmodifiable(projects.proposals);
  }

  /// Marks to-do [id] done (or reopens it) on the desktop and updates the local board immediately.
  void setTodoDone(int id, {bool done = true}) {
    projects.setTodoDoneLocal(id, done: done);
    _send({'t': 'todo_done', 'id': id, 'done': done});
  }

  @override
  Future<void> launchProactiveProposal(int id) async {
    projects.removeProposalLocal(id);
    _send({'t': 'proactive_launch', 'id': id});
  }

  @override
  void dismissProactiveProposal(int id) {
    projects.removeProposalLocal(id);
    _send({'t': 'proactive_dismiss', 'id': id});
  }

  final _generatingProactive = ValueNotifier<bool>(false);
  final _generatingProactiveProject = ValueNotifier<String?>(null);
  Timer? _proactiveTriggerAckTimer;

  @override
  ValueListenable<bool> get generatingProactive => _generatingProactive;

  @override
  ValueListenable<String?> get generatingProactiveProject => _generatingProactiveProject;

  @override
  Future<void> triggerProactiveNow({String? project}) async {
    if (!_hostReady || _generatingProactive.value) return;
    final trimmed = project?.trim();
    final target = (trimmed != null && trimmed.isNotEmpty) ? trimmed : null;
    _generatingProactiveProject.value = target;
    _generatingProactive.value = true;
    _proactiveTriggerAckTimer?.cancel();
    _proactiveTriggerAckTimer = Timer(const Duration(seconds: 5), () {
      _proactiveTriggerAckTimer = null;
      _generatingProactiveProject.value = null;
      _generatingProactive.value = false;
    });
    _send({'t': 'proactive_trigger', 'project': ?target});
  }

  int? _activeProjectViewId;

  @override
  int? get activeProjectViewId => _activeProjectViewId;

  @override
  Future<void> openProjectView(int id) async {
    final item = projects.findProjectView(id);
    if (item != null) {
      _activeProjectViewId = id;
      display.callTool('show', item.view);
      notifyListeners();
    }
    _send({'t': 'project_view_open', 'id': id});
  }

  @override
  void dismissProjectView(int id) {
    projects.dismissProjectViewLocal(id);
    final wasActive = _activeProjectViewId == id;
    if (wasActive) {
      _activeProjectViewId = null;
      display.callTool('clear', const {});
      _send({'t': 'home'});
      notifyListeners();
    }
    _send({'t': 'project_view_dismiss', 'id': id});
  }

  @override
  void dismissActiveProjectView() {
    final id = _activeProjectViewId;
    if (id == null) {
      goHome();
      return;
    }
    dismissProjectView(id);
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
    if (micMuted && !isSpeaking) presence.reset();
    if (!micMuted) {
      // Exclusive microphone ownership: mute all other listening Minervas before unmuting this one.
      _syncListening(claimExclusive: true);
    }
    _send({'t': 'mic_mute', 'on': micMuted});
    if (micMuted) _syncListening();
    notifyListeners();
  }

  @override
  void goHome() {
    final changed = _activeProjectViewId != null;
    _activeProjectViewId = null;
    display.callTool('clear', const {});
    // The desktop forgets the view too, or it would come back when the phone joins again.
    _send({'t': 'home'});
    if (changed) notifyListeners();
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

  /// Searches contacts on the Android phone for the desktop's `contact(action: "phone_search")`
  /// (replaced in tests).
  @visibleForTesting
  Future<Map<String, dynamic>> Function({String query, int limit}) searchPhoneContacts =
      PhoneContacts.search;

  /// The result of the `phone_contacts` RPC: `{text, contacts, total, truncated}` or an error.
  @visibleForTesting
  Future<Map<String, Object?>> phoneContactsResult(Map<String, dynamic> args) async {
    try {
      final query = args['query'] is String ? args['query'] as String : '';
      final limit = ((args['limit'] as num?)?.toInt() ?? 25).clamp(1, 100);
      final res = await searchPhoneContacts(query: query, limit: limit);
      final contacts = res['contacts'] is List ? res['contacts'] as List : const [];
      final total = (res['total'] as num?)?.toInt() ?? contacts.length;
      final truncated = res['truncated'] == true || total > contacts.length;
      return {
        'text': 'ok',
        'contacts': contacts,
        'total': total,
        'truncated': truncated,
      };
    } catch (e) {
      final msg = '$e'.trim();
      return {'text': msg.startsWith('error:') ? msg : 'error: $msg', 'error': true};
    }
  }

  Future<void> _runTool(Map<String, dynamic> m) async {
    final id = m['id'];
    final name = '${m['name']}';
    final args = (m['args'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
    if (name == 'confirm') {
      if (id != null) {
        if (onNeedFullScreenDisplay != null) await onNeedFullScreenDisplay!();
        link.send({'t': 'result', 'id': id, ...await confirmResult(args)});
      }
      return;
    }
    if (name == 'camera') {
      // Never replayed: a photo is taken only when asked for.
      if (id != null) link.send({'t': 'result', 'id': id, ...await photoResult(args)});
      return;
    }
    if (name == 'phone_contacts') {
      // Never replayed: phone contacts are queried only on demand.
      if (id != null) _send({'t': 'result', 'id': id, ...await phoneContactsResult(args)});
      return;
    }
    if (name.startsWith('phone_')) {
      if (id == null) return;
      if (onPhoneToolStart != null) await onPhoneToolStart!();
      if (const {'phone_click', 'phone_type', 'phone_key', 'phone_scroll', 'phone_swipe', 'phone_open'}.contains(name)) {
        _actedOnPhone = true;
      }
      final (text, error, png) = await phoneControl.run(name, args);
      link.send({'t': 'result', 'id': id, 'text': text, 'error': error, if (png != null) 'png': base64Encode(png)});
      return;
    }
    // A live view the brain shows (not a replay): expand an active assistant overlay to the full
    // app, or bring Minerva back after it used other apps on the phone.
    if (id != null && const {'show', 'html', 'graph', 'form', 'video'}.contains(name)) {
      if (onNeedFullScreenDisplay != null) await onNeedFullScreenDisplay!();
      if (_actedOnPhone && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        _actedOnPhone = false;
        await phoneControl.front();
      }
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

  /// Feeds incoming voice samples as if they came from the desktop over the link.
  @visibleForTesting
  void handleVoiceForTest(Float32List samples) => _onAudio((RemoteProtocol.kindVoice, samples));

  void _onAudio((int, Float32List) a) {
    if (a.$1 != RemoteProtocol.kindVoice || !_hostReady) return;
    _received++;
    _floor.enqueueVoice(_floorId, a.$2);
  }

  /// Feeds mic samples as if they came from the phone's microphone.
  @visibleForTesting
  void handleMicForTest(Float32List samples) => _onMic(samples);

  void _onMic(Float32List samples) {
    if (muted || isPeerSpeaking) return;
    if (!micMuted && !isSpeaking) presence.addAudio(samples, 16000);
    if (!_hostReady) return;
    // Keep sending echo-cancelled mic frames while micMuted so the desktop's VAD-only
    // listener can pause/wait politely without transcribing commands.
    onSendAudioForTest?.call(RemoteProtocol.kindMic, samples);
    link.sendAudio(RemoteProtocol.kindMic, samples);
  }


  /// Back in the foreground: resume if suspended, reconnect at once instead of waiting for the
  /// next retry, ensure audio is running, and tell the desktop if phone control changed.
  void resumed() {
    link.resume();
    if (_hostReady && !_floor.backend.running && _lastPlayRate != null) {
      unawaited(_floor.ensureStarted(_floorId, _lastPlayRate!));
    }
    _actedOnPhone = false;
    unawaited(refreshControl());
  }

  /// Reads the phone control's setup again, and sends it to the desktop when it changed.
  Future<void> refreshControl() async {
    if (await phoneControl.refresh() && _hostReady) link.send({'t': 'control', ...phoneControl.status});
  }

  /// Opened as the phone's assistant: resume/reconnect at once so the mic streams to the desktop
  /// immediately, optionally unmuting the microphone when the user explicitly invoked assist.
  void listenNow({bool unmute = false}) {
    link.resume();
    if (_hostReady && !_floor.backend.running && _lastPlayRate != null) {
      unawaited(_floor.ensureStarted(_floorId, _lastPlayRate!));
    }
    if (unmute) {
      if (_hostReady) {
        if (micMuted) {
          toggleMicMute();
        } else {
          _syncListening(claimExclusive: true);
        }
      } else {
        _unmuteOnNextState = true;
      }
    } else {
      _unmuteOnNextState = false;
    }
  }

  /// Temporarily disconnects the relay link (e.g. when a standalone assistant overlay closes) so
  /// the desktop stops treating the phone as connected and resumes listening on its own mic.
  Future<void> suspend() async {
    _unmuteOnNextState = false;
    await link.suspend();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    link.removeListener(notifyListeners);
    _floor.removeListener(_onFloorChange);
    _floor.unregister(_floorId);
    if (_ownsFloor) _floor.dispose();
    unawaited(link.close());
    phoneControl.dispose();
    presence.dispose();
    display.dispose();
    usage.dispose();
    projects.removeListener(_syncProposals);
    projects.dispose();
    _pendingProposals.dispose();
    _proactiveTriggerAckTimer?.cancel();
    _generatingProactive.dispose();
    _generatingProactiveProject.dispose();
    super.dispose();
  }
}
