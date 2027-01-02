import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show GlobalKey;
import 'package:path_provider/path_provider.dart';

import '../audio/native_audio.dart';
import 'desktop_window.dart';
import 'dev_env.dart';
import 'host_platform.dart';
import '../brain/antigravity_session.dart';
import '../brain/brain_session.dart';
import '../brain/gemini_computer_session.dart';
import '../brain/codex_session.dart';
import '../brain/fallback.dart';
import '../brain/idle_compaction.dart';
import '../brain/models.dart';
import '../brain/omlx_session.dart';
import '../brain/system_prompt.dart';
import '../brain/untrusted.dart';
import '../camera/camera_tools.dart';
import '../display/display.dart';
import '../display/display_runner.dart';
import '../l10n/l10n.dart';
import '../mcp/display_mcp_server.dart';
import '../mcp/external_mcp.dart';
import '../mcp/mcp_oauth.dart';
import '../mcp/mcp_tools.dart';
import '../mcp/tool_catalog.dart';
import '../mcp/tool_images.dart';
import '../presence/presence.dart';
import '../projects/project_views.dart';
import '../projects/projects.dart';
import '../remote/pairing.dart';
import '../remote/phone_host.dart';
import '../remote/phone_keys.dart';
import '../remote/phone_tools.dart';
import '../remote/protocol.dart';
import '../remote/sent_projects.dart';
import '../computer/computer_tools.dart';
import '../contacts/contact_tools.dart';
import '../routines/routines.dart';
import '../store/secrets.dart';
import '../store/job_locks.dart';
import '../store/store.dart';
import '../store/file_modes.dart';
import '../telegram/telegram.dart';
import '../telegram/telegram_proactive.dart';
import '../telegram/telegram_tools.dart';
import '../tools/command_tools.dart';
import '../tools/history_tools.dart';
import '../tools/memory_tools.dart';
import '../tools/skill_tools.dart';
import '../todos/todos.dart';
import '../tools/tool_provider.dart';
import '../usage/usage.dart';
import '../vault/vault.dart';
import '../vault/vault_tools.dart';
import '../workers/phone_call_worker.dart';
import '../workers/startup_recovery.dart';
import '../workers/workers.dart';
import '../voice/audio_file.dart';
import '../voice/listener.dart';
import '../voice/model_store.dart';
import '../voice/biometrics.dart';
import '../voice/speaker.dart';
import '../voice/speaker_id.dart';
import '../voice/noise_floor.dart';
import '../voice/speech_hold.dart';
import '../voice/speech_tracker.dart';
import '../voice/voice_gate.dart';
import '../voice/voice_levels.dart';
import '../voice/voice_pin.dart';
import '../voice/voice_profile.dart';
import '../voice/voice_speakers.dart';
import '../voice/voice_tools.dart';
import '../voice/wake_word.dart';
import '../webhooks/resend.dart';
import '../webhooks/webhook_tools.dart';
import '../webhooks/webhooks.dart';
import 'assistant_ui.dart';

import 'settings.dart';

/// Wires voice, brain and display together (docs/design.md §2 and §5).
///
/// Mic (echo-cancelled) → [Listener] → [BrainSession] → sentences → [Speaker] → [NativeAudio].
/// Display tool calls arrive through the embedded MCP server; partial tool input streams into
/// the [DisplayController] while the brain is still writing it.
class Assistant extends ChangeNotifier implements AssistantUi, AssistantSettings {
  Assistant({
    required this.models,
    this.voice = defaultVoice,
    DesktopWindow? window,
    this.speechSilence = const Duration(milliseconds: 600),
    Duration? mutedSpeechSilence,
    this.mutedSpeechSilenceMin = SpeechHold.defaultMinBackoff,
    this.mutedSpeechSilenceMax = SpeechHold.defaultMaxBackoff,
    this.retryRandom,
    this.incomingVoiceOnset = const Duration(milliseconds: 96),
    this.incomingVoiceEndSilence = const Duration(milliseconds: 400),
    this.incomingVoiceThreshold = 0.03,
    this.turnDetachAfter = defaultTurnDetachAfter,
    this.maxDetachedTurns = defaultMaxDetachedTurns,
    DateTime Function()? clock,
  })  : window = window ?? DesktopWindow(),
        _fixedMutedSpeechSilence = mutedSpeechSilence,
        _clock = clock ?? DateTime.now;

  /// How long a foreground conversation turn may stay busy before a new user message detaches it
  /// to a background worker and forks the foreground session.
  static const defaultTurnDetachAfter = Duration(seconds: 30);

  /// Maximum number of detached conversation turns running concurrently.
  static const defaultMaxDetachedTurns = 3;

  /// Threshold after which a new user message detaches the busy foreground turn.
  final Duration turnDetachAfter;

  /// Cap on simultaneous detached conversation turns.
  final int maxDetachedTurns;

  final ModelStore models;

  /// The conversation's model (the main brain), the workers' and computer use's, saved in the store.
  @override
  ModelChoice brainModel = defaultBrainModel;
  @override
  ModelChoice workerModel = defaultWorkerModel;
  @override
  ModelChoice computerModel = defaultComputerModel;

  /// Their backups, in order (see [AssistantSettings.brainFallbacks]).
  @override
  List<ModelChoice> brainFallbacks = const [];
  @override
  List<ModelChoice> workerFallbacks = const [];
  @override
  List<ModelChoice> computerFallbacks = defaultComputerFallbacks;

  /// The conversation's choices in order: [brainModel] then its backups.
  List<ModelChoice> get brainChain => fallbackChain(brainModel, brainFallbacks);

  /// What the conversation runs on now: [brainModel], or a backup while its provider is out.
  @override
  ModelChoice activeBrainModel = defaultBrainModel;

  /// Providers out for now (usage limit or signed out), shared with the workers.
  late final ProviderLimits limits;

  /// The plan usage of the providers the brain and the workers run on, for the status bar.
  late final UsageMonitor usage;

  @override
  ProviderOut? providerOut(BrainProvider provider) => limits.out(provider);

  /// Said to the brain with the next message after it moved to another provider (that
  /// conversation does not have what was said on the other one).
  String? _switchNote;

  /// Said to the forked foreground session about turns still running in the background.
  String? _detachedNote;

  /// The last message sent to the brain, sent again on the next provider when its own is out.
  String? _lastSent;

  /// The models of each provider's installed agent (absent until it first reported them).
  final _catalogs = <BrainProvider, ModelCatalog>{};

  @override
  ModelCatalog? catalogFor(BrainProvider provider) => _catalogs[provider];

  /// Providers whose agent is not installed or not signed in (it could not list its models).
  @override
  final unavailableProviders = <BrainProvider>{};

  /// Why Claude Code says fast mode can't be used on this account (a reason code such as
  /// `extra_usage_disabled`), else null.
  @override
  String? fastUnavailable;

  /// Supertonic 3 speaker id: 0–4 are female voices (F1–F5), 5–9 male (M1–M5); the one in the
  /// store once started.
  @override
  int voice;

  /// Configured assistant name / primary wake word (default "Minerva"), saved in `kv.assistant_name`.
  @override
  String assistantName = defaultAssistantName;

  /// Allowed wake-word aliases / variants, saved in `kv.wake_aliases`.
  @override
  List<String> wakeAliases = WakeWord.defaultMinervaAliases;

  /// Wake word mode (see [WakeMode]): [defaultWakeMode] unless the store's `wake_mode` says
  /// otherwise, read at launch.
  @override
  WakeMode wakeMode = defaultWakeMode;

  final _recentHeard = <String>[];

  @override
  List<String> get recentHeard => List.unmodifiable(_recentHeard);

  /// Minutes another voice keeps the wake word on, and the [VoiceGate]'s conversation window:
  /// [defaultWakeTimeout] unless the store's `wake_timeout` says otherwise, read at launch.
  int wakeTimeout = defaultWakeTimeout;
  VoiceIdState voiceId = VoiceIdState.off;

  final _wake = WakeWord();

  /// The owner's voice, which tells others' apart in automatic wake word mode and when
  /// confirming the owner's voice.
  late final VoiceProfile _profile;

  /// A voice that is not the owner's was heard less than [wakeTimeout] minutes ago.
  bool _foreign = false;
  Timer? _foreignTimer;
  bool _confirmingOwner = false;

  /// Replaced in tests to simulate fingerprint/PIN confirmation.
  @visibleForTesting
  Future<AuthResult> Function()? checkOwnerForTest;

  @visibleForTesting
  VoiceGate get voiceGateForTest => _gate;

  @visibleForTesting
  void debugSetForeign(bool on) => _setForeign(on);

  @visibleForTesting
  int get turnLevelForTest => _turnLevel;

  @visibleForTesting
  void configureVoiceIdForTest({
    required VoiceProfile profile,
    required VoiceSpeakers speakers,
    VoiceIdState state = VoiceIdState.ready,
  }) {
    _profile = profile;
    _speakers = speakers;
    voiceId = state;
  }

  @visibleForTesting
  bool get bargeInDeferredForTest => _bargeInDeferred;

  @visibleForTesting
  bool get ignoredSpeechActiveForTest => _ignoredSpeechActive;

  /// Replaced in tests to observe listener flushes without starting ONNX models.
  @visibleForTesting
  Future<void> Function()? flushListenerForTest;

  /// Replaced in tests to observe listener resets (discarding buffered audio) without ONNX models.
  @visibleForTesting
  VoidCallback? resetListenerForTest;

  /// Replaced in tests to observe listener VAD-only mode switches without ONNX models.
  @visibleForTesting
  void Function(bool vadOnly)? setVadOnlyForTest;

  /// Replaced in tests to observe mic chunks forwarded to the listener.
  @visibleForTesting
  void Function(Float32List samples)? addListenerAudioForTest;

  /// Replaced in tests to inject controllable [BrainSession] instances (foreground + forked).
  @visibleForTesting
  BrainSession Function({
    required BrainProvider provider,
    required String model,
    required String? effort,
    required bool fast,
    required String systemPrompt,
    required String mcpUrl,
    required String workDir,
    required String? sessionId,
    void Function(String id)? onSessionId,
    String? forkFromSessionId,
    bool allowCrashRetry,
    bool describe,
    bool fileTools,
    bool toolSearch,
    String autocompact,
    bool replayUserMessages,
  })? createBrainForTest;

  /// Replaced in tests to capture turns sent to the brain without starting a CLI session.
  @visibleForTesting
  void Function(String text)? askForTest;

  /// Replaced in tests to intercept TTS requests without starting the Supertonic isolate.
  @visibleForTesting
  void Function(int generation, String text, String? lang)? speakForTest;

  @visibleForTesting
  void handleHeardForTest(HeardEvent e) => _onHeard(e);

  @visibleForTesting
  void handleMicForTest(Float32List samples) => _onMic(samples);

  @visibleForTesting
  void handlePhoneMicForTest(Float32List samples) => _onPhoneMic(samples);

  @visibleForTesting
  void sayForTest(String text, {String? lang}) => _say(text, lang: lang);

  @visibleForTesting
  void handleSpeechForTest(Speech s) => _onSpeech(s);

  @visibleForTesting
  void handleBrainForTest(BrainEvent e) => _onBrain(e);

  @visibleForTesting
  void onAudioIdleForTest() => _onAudioIdle();

  @visibleForTesting
  bool get userSpeakingForTest => _userSpeaking;

  @visibleForTesting
  bool get speechPausedForTest => _speechPaused;

  @visibleForTesting
  bool get speechHoldingForTest => _speechHold.holding;

  @visibleForTesting
  bool get incomingVoiceActiveForTest => _incomingVoiceActive;

  @visibleForTesting
  Duration? get activeRetryDelayForTest => _activeRetryDelay;

  @visibleForTesting
  InterruptedSpeech? get pendingInterruptedForTest => _speechTracker.pending;

  @visibleForTesting
  String? takeInterruptedNoteForTest() => _speechTracker.takeContextNote();

  @visibleForTesting
  void Function(String sent)? sendToBrainForTest;

  /// Formats the interrupted-speech context note (consuming it once) for a user turn.
  @visibleForTesting
  String formatInterruptedPrefix({required bool isUserTurn}) {
    if (!isUserTurn) return '';
    final note = _speechTracker.takeContextNote();
    return note == null ? '' : '$note ';
  }

  @visibleForTesting
  int get generationForTest => _generation;

  @visibleForTesting
  int get activeDetachedTurns => _runningDetachedIds.length;

  @visibleForTesting
  bool get detachBargeInPendingForTest => _detachBargeInPending;

  @visibleForTesting
  String? get activeSessionIdForTest => _activeSlot?.sessionId ?? _brain.currentSessionId;

  @visibleForTesting
  Future<void> ensureSpareMcpForTest() => _ensureSpareMcpPair();

  @visibleForTesting
  void handleTelegramForTest(String text) => _onTelegram(text);

  @visibleForTesting
  void handleDisplayEventForTest(String event) => _onDisplayEvent(event);

  @visibleForTesting
  void handleWebhookForTest(Map<String, dynamic> ev) => _onWebhook(ev);

  @visibleForTesting
  void drainNoticesForTest() => _drainNotices();

  @visibleForTesting
  void askDirectForTest(
    String text, {
    bool telegram = false,
    bool notice = false,
    int level = 3,
    String? speaker,
  }) =>
      _ask(text, telegram: telegram, notice: notice, level: level, speaker: speaker);

  @visibleForTesting
  bool get isTelegramTurnForTest => _telegramTurn;

  @visibleForTesting
  bool get lastOnTelegramForTest => _lastOnTelegram;

  @visibleForTesting
  bool get isCompactingForTest => _activeSlot?.compacting ?? false;

  @visibleForTesting
  List<String> get queuedNoticesForTest => [for (final n in _notices) n.text];

  @visibleForTesting
  List<String> get unsaidForTest => List.unmodifiable(_unsaid);

  /// Headless bootstrap for integration tests: opens [store], [vault], [workers], [providers],
  /// real per-session [DisplayMcpServer] pairs, and [_brain] without loading ONNX voice models.
  @visibleForTesting
  Future<void> startBrainForTest({
    required String dataDir,
    Telegram? telegram,
    bool useMemoryStore = true,
  }) async {
    store = useMemoryStore ? Store.memory(dataDir) : await Store.open(dataDir);
    final jobLocks = _jobLocks = JobLocks(store, clock: _clock);
    limits = ProviderLimits(store: store, onChange: notifyListeners);
    usage = UsageMonitor(providers: () => const {});
    activeBrainModel = limits.pick(brainChain);
    _profile = VoiceProfile('${store.dir}/voice_profile.json', model: speakerFile);
    _speakers = VoiceSpeakers('${store.dir}/voice_speakers.json', model: speakerFile);
    _levels = VoiceLevels(get: store.get, set: store.set);
    _pin = VoicePin('${store.dir}/voice_pin.json');
    _secrets = MemorySecrets();
    vault = await Vault.open('${store.dir}/vault', keys: _secrets);
    externalMcp = ExternalMcp('${store.dir}/mcp_servers.json', fill: vault.substitute);
    projects = Projects('${store.dir}/projects');
    projectViews = ProjectViews(store: store, projects: projects);
    this.telegram = telegram;
    workers = Workers(
      store: store,
      hostTools: [
        CommandTools(vault: vault, protect: _protectedFiles),
        MemoryTools(store, readOnly: true),
        HistoryTools(store),
        SkillTools(_skillsDir, readOnly: true),
        VaultTools(vault, worker: true, protect: _protectedFiles),
        McpTools(externalMcp, readOnly: true),
        projectViews,
      ],
      projects: projects,
      scrub: vault.scrubResult,
      notify: notify,
      limits: limits,
      unavailable: unavailableProviders,
      locks: jobLocks,
      clock: _clock,
    )..addListener(notifyListeners);
    routines = Routines(store: store, notify: notify, projects: projects, vault: vault, protect: _protectedFiles, locks: jobLocks);
    todos = Todos(store: store, projects: projects);
    providers = [
      CommandTools(vault: vault, protect: _protectedFiles),
      VaultTools(vault, protect: _protectedFiles),
      McpTools(externalMcp),
      MemoryTools(store),
      HistoryTools(store),
      ContactTools(store: store, onPhone: () => onPhone, phone: (_) async => null),
      SkillTools(_skillsDir),
      workers,
      routines,
      todos,
      projectViews,
      if (this.telegram != null) TelegramTools(this.telegram!, protect: _protectedFiles),
      CameraTools(onPhone: () => onPhone, phone: (_) async => null),
      VoiceTools(speakers: _speakers, levels: _levels, owner: _profile, knownTools: () => _toolNames),
    ];
    final pair = await _createAndStartMcpPair();
    _installActiveSlot(_newBrain(mcpPair: pair), pair);
    await _brain.start();
    await _ensureSpareMcpPair();
    ready = true;
    notifyListeners();
  }

  /// Exposes [StartupRecovery.recover] using this assistant's store, locks and workers (tests).
  @visibleForTesting
  Future<StartupRecoveryReport> recoverForTest({bool notifyAssistant = true}) =>
      StartupRecovery.recover(
        store: store,
        locks: _jobLocks!,
        workers: workers,
        notify: notify,
        notifyAssistant: notifyAssistant,
      );


  /// The PIN that confirms where there is no fingerprint: a salted hash in
  /// `<data dir>/voice_pin.json`, read at launch (set it with tool/voice_pin.dart).
  late final VoicePin _pin;

  Timer? _logRotation;

  /// Which orders are confirmed first, from the voices heard lately.
  final _gate = VoiceGate();

  /// What was said and waits for the owner to confirm it is theirs, or null.
  _Held? _held;

  /// The other people's voices, told apart and given a level by the owner (the `voice_*` tools).
  late final VoiceSpeakers _speakers;

  /// What levels 1 and 2 may use.
  late final VoiceLevels _levels;

  /// What the turn in progress may do (see `voice_levels.dart`): 3 for all that does not come by
  /// voice; a tool beyond it asks for the owner's fingerprint first ([_elevate]).
  int _turnLevel = 3;

  /// The owner's fingerprint asked for in turn [_elevatingFor]: its other tools wait for the
  /// same answer.
  Future<bool>? _elevating;
  int _elevatingFor = -1;

  /// The level and speaker tag of the last voice turn, for what a barge-in carries over.
  int _lastLevel = 3;
  String? _lastSpeaker;

  /// How long the owner has to confirm; then the order is dropped.
  static const confirmTimeout = Duration(seconds: 60);

  /// Wrong PINs in one confirmation before the order is dropped.
  static const _pinTries = 3;

  @override
  PinPrompt? pinPrompt;
  Completer<String?>? _pinEntry;
  int _pinSeq = 0;

  bool get wakeActive => wakeMode == WakeMode.on || (wakeMode == WakeMode.auto && _foreign);

  @override
  bool get foreignVoice => wakeMode == WakeMode.auto && _foreign;

  bool _phoneCallAvailable = false;

  /// Whether the ESP32 HFP phone bridge (`minerva-call` + serial port) was detected at startup.
  bool get phoneCallAvailable => _phoneCallAvailable;

  /// Whether automatic answering of incoming HFP phone calls is enabled (persisted; default on when hardware exists).
  bool get incomingCallsEnabled =>
      _phoneCallAvailable && ready && store.get(PhoneCallWorker.incomingEnabledKey) != 'false';

  /// Toggles automatic answering of incoming HFP phone calls and persists the preference.
  void setIncomingCallsEnabled(bool on) {
    if (!_phoneCallAvailable || !ready) return;
    store.set(PhoneCallWorker.incomingEnabledKey, on ? null : 'false');
    unawaited(workers.setIncomingCallsEnabled(on));
    notifyListeners();
  }

  /// Whether automatic in-app proactive task suggestions are enabled (persisted; default on).
  @override
  bool get telegramProactive => !ready || store.get(TelegramProactive.enabledKey) != 'false';

  @override
  void setTelegramProactive(bool enabled) {
    if (!ready || telegramProactive == enabled) return;
    store.set(TelegramProactive.enabledKey, enabled ? null : 'false');
    notifyListeners();
  }

  /// The user can resume talking this long after the answer became audible and it still
  /// counts as the same turn (design §5, continuation merge).
  static const continuationWindow = Duration(seconds: 2);

  final audio = NativeAudio();

  /// The desktop window: the Mac listens only while it is open, and it becomes the orb
  /// while a phone is connected or Minerva works in other apps.
  final DesktopWindow window;
  @override
  final display = DisplayController();
  @override
  final presence = PresenceSignal();

  /// The paired phone remote, once a phone was allowed (see [openPairing]).
  PhoneHost? phone;

  /// The paired phone's device key and what is known of it.
  late final PhoneKeys phoneKeys;

  /// The pairing room behind the QR code, while the pairing dialog is open.
  PairingHost? pairingHost;

  /// The vault key and the phone's key: the login Keychain on the Mac.
  late final SecretStore _secrets;

  /// Webhooks from third parties at this Mac's own address, through the relay.
  Webhooks? webhooks;

  /// The written channel: the user's chat with a Telegram bot (token in the vault).
  Telegram? telegram;

  /// In-app proactive task suggestions shown on macOS and mobile (never sent to Telegram).
  TelegramProactive? proactive;

  final _pendingProposals = ValueNotifier<List<ProactiveProposal>>(const []);

  @override
  ValueListenable<List<ProactiveProposal>> get pendingProposals => _pendingProposals;

  final _generatingProactive = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool> get generatingProactive => _generatingProactive;

  final _generatingProactiveProject = ValueNotifier<String?>(null);

  @override
  ValueListenable<String?> get generatingProactiveProject => _generatingProactiveProject;

  /// What built the display, so it can move to the phone and back.
  final _displayLog = DisplayLog();

  /// A phone is connected: it is the mic, the speaker and the display ("Mac callado").
  bool get onPhone => phone?.active ?? false;

  late final Listener _listener;
  bool _listenerReady = false;
  int _flushingMic = 0;
  bool _discardFlush = false;
  DateTime? _discardSpeechBefore;
  bool _disposed = false;
  int _langSyncSeq = 0;
  int _hwSyncSeq = 0;
  late final Speaker _speaker;
  /// The conversation, on [brainModel]'s provider (replaced when switched or forked).
  late BrainSession _brain;
  StreamSubscription<BrainEvent>? _brainSub;
  _BrainSlot? _activeSlot;
  _TurnContext? _activeTurn;
  Timer? _detachTimer;
  _BrainMcpPair? _spareMcpPair;
  Future<_BrainMcpPair>? _spareMcpFuture;
  _PendingFork? _pendingFork;
  _PendingUserTurn? _pendingAfterCompaction;
  Future<void> _sendChain = Future.value();
  final _runningDetachedIds = <int>{};
  final _detachedTitles = <int, String>{};
  final _detachedSlots = <int, _BrainSlot>{};
  final _subs = <StreamSubscription<Object?>>[];

  /// Minerva's own data: history, memories, workers, routines (and skills on disk).
  late final Store store;

  /// Persistent locks for in-flight jobs (workers, routines, brain turns, Telegram, webhooks).
  JobLocks? _jobLocks;
  int _lockSeq = 0;
  (String, String)? _activeNoticeLock;

  /// Minerva's own tools besides the display (served from our MCP server, not the brain's
  /// built-ins): commands, memories, history, skills, workers (computer use among them) and
  /// routines. The Mac's and the phone's screens are the computer-use workers' alone.
  late final List<ToolProvider> providers;
  late final Workers workers;
  late final Routines routines;
  late final Todos todos;
  late final ProjectViews projectViews;

  /// Credentials the brain uses by placeholder without seeing them (design §3.9).
  late final Vault vault;

  /// Third parties' MCP servers, proxied through Minerva's own tools (see [ExternalMcp]).
  late final ExternalMcp externalMcp;

  String get _skillsDir => '${store.dir}/skills';

  /// Folders the user works on with Minerva (see lib/projects/projects.dart).
  late final Projects projects;

  /// Worker reports and routine prompts waiting for the brain to be free.
  final _notices = <({String text, String? lockType, String? lockId, DetachedOriginChannel? originChannel})>[];

  /// Telegram messages waiting for the brain to be free (they go before the notices).
  final _telegramInbox = <({String text, String? lockId})>[];

  /// The user last talked to Minerva on Telegram (not by voice or on the display): worker
  /// reports, routines and webhooks are answered there too, until they talk again (and while
  /// the window is closed, see [Telegram.answersNotice]).
  bool _lastOnTelegram = false;

  /// The turn in progress answers on Telegram: its text is sent there, not spoken.
  bool _telegramTurn = false;
  final _telegramText = StringBuffer();
  Timer? _typingTimer;
  Timer? _noticeTimer;

  /// Compacts the conversation after a while with nothing going on, before its context fills.
  IdleCompaction? _idleCompaction;
  bool _userSpeaking = false;

  /// What the brain has said in the current turn (saved to the history when it ends).
  final _reply = StringBuffer();

  /// What Minerva would have said while she was muted and Telegram could not be written to: told
  /// to the user when the sound comes back (see [_drainNotices]).
  final _unsaid = <String>[];

  /// Goes with each message to the brain while she is muted and there is no Telegram chat (with
  /// one, the answer is written there: [Telegram.turnTag]).
  static const _mutedNote = '[muted: the Mac\'s sound is off (muted or at volume 0), so the user cannot hear you '
      'and you cannot speak. What you say now is held and told to them when the sound comes back; the display '
      'still works]';

  /// Wraps what Minerva shows (display and presence) so the brain can capture it.
  @override
  final GlobalKey screenKey = GlobalKey(debugLabel: 'minerva-screen');

  static const _snapshotTool = McpTool(
    'snapshot',
    'Image of Minerva\'s own display now, to check a view you showed (layout, fit).',
    {'type': 'object', 'properties': {}},
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static const _windowTool = McpTool(
    'minerva_window',
    'Minerva\'s window. It shrinks to the orb by itself while computer use acts on other apps; any '
        'view you show (show, html, graph, form, video) brings it back. orb: shrink now; full: bring it back.',
    {
      'type': 'object',
      'properties': {
        'mode': {
          'type': 'string',
          'enum': ['orb', 'full'],
        },
      },
      'required': ['mode'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static final _languageTool = McpTool(
    'set_language',
    'Minerva\'s language (screen texts and voice); system: the Mac\'s. Only when the user asks to '
        'change it for good.',
    {
      'type': 'object',
      'properties': {
        'language': {
          'type': 'string',
          'enum': ['system', ...languageChoices],
        },
      },
      'required': ['language'],
    },
    annotations: const McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  /// Display tools that put something in front of the user: the window comes back to full size
  /// for them, also while Minerva works in other apps.
  static const _showingTools = {'show', 'html', 'graph', 'form', 'video'};

  /// Minerva's own secrets, which the file and command tools don't touch.
  List<String> get _protectedFiles => [
        '${HostPlatform.homeDir()}/.config/minerva/omlx.json',
        '${store.dir}/omlx_sessions',
        '${store.dir}/vault',
        '${store.dir}/secrets',
        '${store.dir}/voice_pin.json',
        '${store.dir}/voice_profile.json',
        '${store.dir}/voice_speakers.json',
        '${store.dir}/webhooks/hooks.json',
        '${store.dir}/webhooks/secret',
        '${store.dir}/webhooks/certs',
      ];

  /// All the display's tools: a turn started by a webhook can use them ([Untrusted.webhookTools]).
  static final _displayTools = {for (final t in DisplayController.toolSpecs) t.name};

  /// Every tool the brain gets from Minerva's MCP server: the display's, the app's own and
  /// [providers]'.
  static List<McpTool> brainTools(List<ToolProvider> providers) => [
        for (final t in DisplayController.toolSpecs) McpTool(t.name, t.description, t.inputSchema, annotations: t.annotations),
        _snapshotTool,
        _windowTool,
        _languageTool,
        VaultTools.requestTool,
        for (final p in providers) ...p.tools,
      ];

  /// Every tool the brain has from Minerva, to check the lists of voice_level_tools.
  Set<String> get _toolNames => {for (final t in brainTools(providers)) t.name};

  /// The turn in progress was started by a webhook or an email (third-party text): tools outside
  /// [Untrusted.webhookTools] and the display wait for the user.
  bool _thirdPartyTurn = false;

  /// The window is the orb because Minerva works in other apps of the Mac (or the user does).
  bool _usingMac = false;

  /// The window is the orb because the user went to another app.
  bool _away = false;

  @override
  void goHome() {
    if (onPhone) unawaited(_onPhoneTool('clear', const {}));
    _clearDisplay();
  }

  ProjectViewItem? _activeProjectView;

  @override
  int? get activeProjectViewId => _activeProjectView?.id;

  /// The view on the display goes away, and from the log the phone and the Mac rebuild it from.
  void _clearDisplay() {
    final hadPv = _activeProjectView != null;
    _activeProjectView = null;
    display.callTool('clear', const {});
    _displayLog.record('clear', const {});
    if (hadPv) _pushState();
    notifyListeners();
  }

  @override
  bool ready = false;
  @override
  String? error;

  bool _muted = false;
  @override
  bool get muted => _muted;

  bool _micMuted = false;
  @override
  bool get micMuted => _micMuted;



  /// Last thing the user said (shown in the status bar).
  @override
  String lastHeard = '';

  /// What the brain is doing right now, e.g. "Searching the web…" (empty when nothing), in the
  /// UI language.
  @override
  String activity = '';

  @override
  int get backgroundJobs => ready ? workers.runningCount : 0;

  @override
  String get linkNote => onPhone ? strings.linkNoteOnPhone : '';

  // Turn state.
  int _generation = 0;
  int _pendingTts = 0;
  final _sentence = StringBuffer();
  bool _barged = false;
  String _lastText = '';
  String _carry = '';
  DateTime? _firstAudioAt;
  DateTime? _turnSpeechEnd;
  Float32List? _earcon;

  final Duration speechSilence;
  final Duration? _fixedMutedSpeechSilence;
  final Duration mutedSpeechSilenceMin;
  final Duration mutedSpeechSilenceMax;
  final math.Random? retryRandom;

  /// Fast local pre-check parameters for detecting incoming room voice before Silero VAD's
  /// `minSpeechDuration` elapses, preventing Minerva from starting TTS playback over active speech.
  final Duration incomingVoiceOnset;
  final Duration incomingVoiceEndSilence;
  final double incomingVoiceThreshold;
  final DateTime Function() _clock;

  /// Samples the next randomized CSMA/CD retry backoff in `[mutedSpeechSilenceMin, mutedSpeechSilenceMax]`
  /// (3–6 s by default), or returns the fixed test override if one was passed.
  Duration nextRetrySilence() =>
      _fixedMutedSpeechSilence ??
      SpeechHold.randomBackoff(
        min: mutedSpeechSilenceMin,
        max: mutedSpeechSilenceMax,
        random: retryRandom,
      );

  /// A reply ready while somebody speaks waits for them to stop before Minerva starts talking
  /// (see [SpeechHold]).
  late final _speechHold = SpeechHold(
    release: _sayHeld,
    silence: speechSilence,
    mutedSilence: _fixedMutedSpeechSilence,
    mutedSilenceMin: mutedSpeechSilenceMin,
    mutedSilenceMax: mutedSpeechSilenceMax,
    random: retryRandom,
  );

  /// Tracks what was actually played vs. cut off on barge-in so the next turn knows what
  /// remained unsaid.
  late final _speechTracker = SpeechTracker(now: _clock);

  /// While [micMuted] or when the pre-check detects incoming speech right before TTS playback
  /// begins, Minerva pauses playback and queues audio chunks here until silence + backoff.
  bool _speechPaused = false;
  final _pausedAudio = <Speech>[];
  Timer? _resumeTimer;
  DateTime? _lastMutedSpeechEnd;
  Duration? _activeRetryDelay;

  final _micNoiseGate = NoiseFloorGate();
  int _incomingOnsetSamples = 0;
  bool _incomingVoiceActive = false;
  Timer? _incomingVoiceSilenceTimer;

  bool _bargeInDeferred = false;
  bool _detachBargeInPending = false;
  bool _ignoredSpeechActive = false;
  VoiceIdentity? _lastSpeechProbe;

  bool get _speakerIdReady => voiceId == VoiceIdState.ready && _profile.ready;
  bool get _shouldDeferBargeIn => _speakerIdReady;

  Duration? get _activeTurnElapsed {
    final turn = _activeTurn;
    if (turn == null) return null;
    final elapsed = _clock().difference(turn.startedAt);
    return elapsed.isNegative ? Duration.zero : elapsed;
  }

  bool get _isCompactingPastThreshold {
    final elapsed = _activeTurnElapsed;
    return ready &&
        _brain.busy &&
        (_activeSlot?.compacting ?? false) &&
        elapsed != null &&
        elapsed >= turnDetachAfter &&
        _runningDetachedIds.length < maxDetachedTurns;
  }

  bool get _canDetachActiveTurn {
    final elapsed = _activeTurnElapsed;
    return ready &&
        !(_activeSlot?.detached ?? true) &&
        _brain.busy &&
        !(_activeSlot?.compacting ?? false) &&
        _activeTurn != null &&
        elapsed != null &&
        elapsed >= turnDetachAfter &&
        _runningDetachedIds.length < maxDetachedTurns;
  }

  void _clearSpeechProbeState() {
    _bargeInDeferred = false;
    _detachBargeInPending = false;
    _ignoredSpeechActive = false;
    _lastSpeechProbe = null;
  }

  /// Whether VAD or live incoming mic energy currently indicates somebody is speaking.
  bool get _someoneSpeaking => _userSpeaking || _incomingVoiceActive;

  int get _incomingOnsetTargetSamples => (16000 * incomingVoiceOnset.inMilliseconds) ~/ 1000;

  /// Remaining silence required after the last detected room voice while [micMuted], or null if
  /// not muted or enough silence has already elapsed.
  Duration? get _mutedSilenceRemaining {
    if (!_micMuted) return null;
    final ended = _lastMutedSpeechEnd;
    if (ended == null) return null;
    final wait = _activeRetryDelay ??= nextRetrySilence();
    final left = wait - DateTime.now().difference(ended);
    return left > Duration.zero ? left : null;
  }

  /// The projects board goes to the phone soon after the workers change ([_projectsSoon]), and
  /// every half minute for what changes on disk ([_projectsTick]).
  Timer? _projectsSoon;
  Timer? _projectsTick;

  /// The voice is playing, on the phone while it is connected, else on the Mac.
  bool get _playing => onPhone ? phone!.playing : audio.isPlaying;

  bool get speaking => _pendingTts > 0 || _playing || _speechPaused || _pausedAudio.isNotEmpty;
  bool get busy =>
      (ready && !(_activeSlot?.detached ?? false) && _brain.busy) ||
      speaking ||
      _speechHold.holding;

  Future<void> start() async {
    try {
      final dataDir = DevEnv.get('MINERVA_DATA_DIR') ??
          (await getApplicationSupportDirectory()).path;
      store = await Store.open(dataDir);
      final jobLocks = _jobLocks = JobLocks(store, clock: _clock);
      _pendingProposals.value = List<ProactiveProposal>.unmodifiable(store.listPendingProactiveProposals());
      _subs.add(store.proactiveProposalsChanges.listen((items) {
        if (_disposed) return;
        _pendingProposals.value = List<ProactiveProposal>.unmodifiable(items);
        _pushProjectsSoon();
      }));
      // Minerva's data and log are the user's alone, whatever a backup or a copy does to ~/Library.
      unawaited(FileModes.tighten(dataDir));
      _logRotation ??= FileModes.keepLogSmall();
      languageSetting.value = validLanguage(store.get('language'));
      for (final p in BrainProvider.values) {
        final c = ModelCatalog.load(store, p);
        if (c != null) _catalogs[p] = c;
      }
      brainModel = ModelChoice.load(store, 'brain', defaultBrainModel);
      workerModel = ModelChoice.load(store, 'workers', defaultWorkerModel);
      brainFallbacks = loadFallbacks(store, 'brain');
      workerFallbacks = loadFallbacks(store, 'workers');
      computerModel = loadComputerModel(store);
      computerFallbacks = loadComputerFallbacks(store);
      limits = ProviderLimits(store: store, onChange: notifyListeners);
      activeBrainModel = limits.pick(brainChain);
      voice = validVoice(int.tryParse(store.get('voice') ?? '')) ?? voice;
      assistantName = WakeWord.normalizeName(store.get('assistant_name'));
      assistantNameSetting.value = assistantName;
      wakeAliases = _loadWakeAliases(store.get('wake_aliases'), assistantName);
      _wake.configure(name: assistantName, aliases: wakeAliases);
      wakeMode = WakeMode.values.where((m) => m.name == store.get('wake_mode')).firstOrNull ?? defaultWakeMode;
      final timeout = int.tryParse(store.get('wake_timeout') ?? '');
      wakeTimeout = timeout != null && timeout >= 1 ? timeout : defaultWakeTimeout;
      _profile = VoiceProfile('${store.dir}/voice_profile.json', model: speakerFile);
      await _profile.load();
      _speakers = VoiceSpeakers('${store.dir}/voice_speakers.json', model: speakerFile);
      await _speakers.load();
      _levels = VoiceLevels(get: store.get, set: store.set);
      _gate.conversation = Duration(minutes: wakeTimeout);
      _pin = VoicePin('${store.dir}/voice_pin.json');
      await _pin.load();
      _secrets = await SecretStore.platform('${store.dir}/secrets');
      vault = await Vault.open('${store.dir}/vault', keys: _secrets);

      // The Telegram chat used to be a plain kv value anyone writing minerva.db could change: it
      // moves into the vault, the only place it is read from now.
      final legacyChat = store.get('telegram_chat');
      if (legacyChat != null) {
        try {
          if (vault['telegram'] != null && vault.value('telegram', 'chat_id') == null) {
            await vault.save('telegram', '', [VaultField('chat_id', legacyChat, secret: false)]);
          }
          if (vault.value('telegram', 'chat_id') != null) store.set('telegram_chat', null);
        } catch (e) {
          debugPrint('telegram: could not move the chat into the vault: $e');
        }
      }

      // Auto-import local ~/.config/minerva/omlx.json into the vault if omlx.api_key is not saved yet.
      final seedOmlx = OmlxConfig.readConfigFile();
      if (seedOmlx != null && seedOmlx.apiKey.isNotEmpty && vault.value(OmlxConfig.vaultName, OmlxConfig.vaultApiKeyField) == null) {
        try {
          await vault.save(
            OmlxConfig.vaultName,
            'oMLX server (OpenAI-compatible API)',
            [
              VaultField(OmlxConfig.vaultApiKeyField, seedOmlx.apiKey, secret: true),
              VaultField(OmlxConfig.vaultBaseUrlField, seedOmlx.baseUrl, secret: false),
            ],
          );
        } catch (e) {
          debugPrint('omlx: could not import config file into vault: $e');
        }
      }
      // Tokens and keys exported by the login shell reach every command: scrubbed like the vault's.
      final loginEnv = await loginEnvironment();
      if (seedOmlx != null && seedOmlx.apiKey.isNotEmpty && vault.value(OmlxConfig.vaultName, OmlxConfig.vaultApiKeyField) == null) {
        vault.scrubEnvironment({...loginEnv, 'OMLX_API_KEY': seedOmlx.apiKey});
      } else {
        vault.scrubEnvironment(loginEnv);
      }

      // OAuth sign-ins of HTTP MCP servers live in the vault, encrypted and scrubbed like its secrets.
      externalMcp = ExternalMcp('${store.dir}/mcp_servers.json',
          fill: vault.substitute, oauth: McpOAuth(VaultOAuthStore(vault)), onSignIn: notify);
      await externalMcp.load();
      projects = Projects('${store.dir}/projects');
      projectViews = ProjectViews(store: store, projects: projects)..addListener(_pushProjectsSoon);
      final phoneCallAvailable = _phoneCallAvailable = PhoneCallWorker.isAvailable();
      workers = Workers(
        store: store,
        hostTools: [
          CommandTools(vault: vault, protect: _protectedFiles),
          MemoryTools(store, readOnly: true),
          HistoryTools(store),
          SkillTools(_skillsDir, readOnly: true),
          VaultTools(vault, worker: true, protect: _protectedFiles),
          McpTools(externalMcp, readOnly: true),
          projectViews,
        ],
        projects: projects,
        scrub: vault.scrubResult,
        notify: notify,
        limits: limits,
        unavailable: unavailableProviders,
        resolve: (c) => c.resolve(_catalogs[c.provider]),
        describe: (c) {
          final m = _catalogs[c.provider]?.find(c.model);
          // Antigravity's thinking level is part of its model (gemini-4-neon-high).
          final level = c.provider == BrainProvider.antigravity ? effortFor(m, c.effort) : null;
          return '${c.provider.label} · ${m?.name ?? c.model}${level == null ? '' : ' ($level)'}';
        },
        catalog: catalogFor,
        // A computer-use worker's own screens' tools (its last screenshot is its own).
        computerTools: () => [ComputerTools(vault: vault), PhoneTools(phone: () => phone, vault: vault)],
        beforeComputerTool: (name, args) async {
          if (ComputerTools.needsScreen(name, args)) await _useMac(true);
        },
        geminiApiKey: () => vault.value(GeminiComputerSession.vaultName, GeminiComputerSession.vaultField),
        omlxConfig: _omlxConfig,
        assistantName: () => assistantName,
        defaultLanguage: () => speechLanguage,
        phoneCallAvailable: () => phoneCallAvailable,
        locks: jobLocks,
        clock: _clock,
      )
        ..addListener(notifyListeners)
        ..addListener(() => presence.workers = workers.runningIds)
        ..addListener(_pushProjectsSoon);
      _applyWorkerModel();
      routines = Routines(
        store: store,
        notify: notify,
        projects: projects,
        vault: vault,
        protect: _protectedFiles,
        locks: jobLocks,
        holdBrainTurnLock: true,
        startWorker: (title, task, {required cwd, required origin, onNoUpdate}) =>
            workers.start(title, task, cwd: cwd, origin: origin, onNoUpdate: onNoUpdate),
      );
      todos = Todos(store: store, projects: projects)..addListener(_pushProjectsSoon);
      if (Platform.environment['MINERVA_NO_WEBHOOKS'] == null) {
        final resend = ResendInbound(apiKey: () => vault.value(ResendInbound.vaultName, ResendInbound.vaultField));
        webhooks = Webhooks(
            relay: _relay,
            dir: '${store.dir}/webhooks',
            onWebhook: _onWebhook,
            enrich: resend.enrich,
            projects: projects,
            startProjectWorker: (title, task, {required cwd, required origin}) => workers.start(
                  title,
                  task,
                  cwd: cwd,
                  origin: origin,
                  allowComputerUse: false,
                  webhook: true,
                ),
            secretOf: (ref) {
              final dot = ref.indexOf('.');
              return dot < 0 ? null : vault.value(ref.substring(0, dot), ref.substring(dot + 1));
            })
          ..addListener(notifyListeners);
      }
      if (Platform.environment['MINERVA_NO_TELEGRAM'] == null) {
        final t = telegram = Telegram(
          token: () => vault.value('telegram', 'token'),
          chatId: () => int.tryParse(vault.value('telegram', 'chat_id') ?? ''),
          dir: '${store.dir}/telegram',
          offset: int.tryParse(store.get('telegram_offset') ?? '') ?? 0,
          onOffset: (o) => store.set('telegram_offset', '$o'),
          assistantName: () => assistantName,
          resolveReplyMessage: _resolveTelegramReplyMessage,
          onMessage: _onTelegram,
          // Same recognizer as the mic (started before polling begins).
          transcribe: (path) async => _listener.transcribe(await AudioFile.decode(path)),
        )..addListener(notifyListeners);
        vault.addListener(t.restart);
      }
      providers = [
        CommandTools(vault: vault, protect: _protectedFiles),
        VaultTools(vault, protect: _protectedFiles),
        McpTools(externalMcp),
        MemoryTools(store),
        HistoryTools(store),
        ContactTools(
          store: store,
          onPhone: () => onPhone,
          // Time for the phone to show the runtime READ_CONTACTS permission dialog if needed.
          phone: (args) async => phone?.call(ContactTools.phoneRpcName, args, timeout: const Duration(seconds: 45)),
        ),
        SkillTools(_skillsDir),
        workers,
        routines,
        todos,
        projectViews,
        if (webhooks != null) WebhookTools(webhooks!),
        if (telegram != null) TelegramTools(telegram!, protect: _protectedFiles),
        CameraTools(
          onPhone: () => onPhone,
          // Time for the phone to ask for the camera permission and focus.
          phone: (args) async => phone?.call(CameraTools.tool.name, args, timeout: const Duration(seconds: 45)),
        ),
        VoiceTools(speakers: _speakers, levels: _levels, owner: _profile, knownTools: () => _toolNames),
      ];
      final lang = speechLanguage;
      final langDir = models.sttDirIfInstalled(lang);
      final hw = Listener.hotwordsFor(assistantName, wakeAliases);
      _speaker = await Speaker.start(modelDir: models.supertonic, voice: voice, language: lang);
      _listener = await Listener.start(
        vadModel: models.vad,
        parakeetDir: models.parakeet,
        language: lang,
        languageModelDir: langDir,
        hotwords: hw.primary,
        aliasHotwords: hw.aliases,
      );
      _listenerReady = true;
      if (_micMuted) _listener.setVadOnly(true);
      if (langDir == null && models.hasLanguageStt(lang)) unawaited(_syncListenerLanguage());
      final activePair = await _createAndStartMcpPair();
      await webhooks?.start();
      _installActiveSlot(_newBrain(mcpPair: activePair), activePair);
      try {
        await _brain.start();
      } catch (e) {
        // Antigravity or Codex missing or signed out: Minerva still starts (so the user can switch
        // back to Claude), and each turn goes to a backup or says the brain failed until it is fixed.
        if (activeBrainModel.provider == BrainProvider.claude) rethrow;
        debugPrint('brain start failed: $e');
      }
      unawaited(_listModels(BrainProvider.antigravity, AntigravitySession.listModels));
      unawaited(_listModels(BrainProvider.codex, CodexSession.listModels));
      _lastOmlxFingerprint = _omlxConfig()?.fingerprint;
      unawaited(_listOmlxModels());
      vault.addListener(_onOmlxVaultChange);
      usage = UsageMonitor(
          providers: () => {for (final c in [...brainChain, ...workers.chain, ...workers.computerChain]) c.provider})
        ..addListener(_pushUsage)
        ..start();
      window.onOpenRequested = () => unawaited(_useMac(false));
      window.onToggleMicMute = toggleMicMute;
      await window.init();

      window.addListener(_syncAudio);
      window.addListener(_syncAway);
      window.addListener(_syncOutput);
      _syncAudio();
      _syncOutput();
      _earcon = _makeEarcon(_speaker.sampleRate);
      presence.addListener(_pushState);
      phoneKeys = PhoneKeys(store, _secrets);
      await phoneKeys.load();
      if (phoneKeys.key != null) _startPhone();

      _subs
        ..add(audio.mic.listen(_onMic))
        ..add(audio.output.listen((o) => presence.addAudio(o.$1, o.$2)))
        ..add(audio.idle.listen((_) => _onAudioIdle()))
        ..add(_listener.events.listen(_onHeard))
        ..add(_speaker.speech.listen(_onSpeech))
        ..add(display.userEvents.listen(_onDisplayEvent))
        ..add(display.vaultSubmissions.listen(_onVaultSubmission));
      unawaited(_ensureSpareMcpPair());
      ready = true;
      presence.wake = wakeActive;
      unawaited(_startVoiceId());
      _updatePresence();
      await StartupRecovery.recover(store: store, locks: jobLocks, workers: workers, notify: notify);
      if (_disposed) return;
      routines.start();
      telegram?.start();
      proactive = TelegramProactive(
        store: store,
        projects: projects,
        todos: todos,
        usage: usage,
        runningWorkersCount: () => workers.runningCount,
        isAssistantBusy: () => busy || _userSpeaking,
        isEnabled: () => telegramProactive,
        projectsBoard: ({int limit = 30}) => workers.projectsBoard(limit: limit),
        generate: _generateProactiveSuggestions,
        startWorker: (title, task, {cwd, origin}) => workers.start(title, task, cwd: cwd, origin: origin),
        clock: _clock,
      )..start();
      proactive!.generating.addListener(_syncProactiveGenerating);
      if (_phoneCallAvailable && Platform.environment['MINERVA_NO_INCOMING_CALLS'] == null) {
        vault.addListener(workers.refreshIncomingCallListener);
        if (incomingCallsEnabled) unawaited(workers.setIncomingCallsEnabled(true));
      }
      _noticeTimer = Timer.periodic(const Duration(seconds: 2), (_) => _drainNotices());
      _idleCompaction = IdleCompaction(
        settings: () => IdleCompactionSettings.from(
            percent: store.get(IdleCompactionSettings.percentKey), minutes: store.get(IdleCompactionSettings.minutesKey)),
        contextUse: () => _brain.contextUse,
        quiet: () =>
            !busy &&
            !_userSpeaking &&
            _notices.isEmpty &&
            _telegramInbox.isEmpty &&
            !(_activeSlot?.compacting ?? false) &&
            _pendingAfterCompaction == null,
        compact: () => _brain.compact(),
        log: debugPrint,
      );
    } catch (e, st) {
      error = '$e';
      debugPrint('assistant start failed: $e\n$st');
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- language

  /// Changes Minerva's language ([code] one of [languageChoices], or null to follow the OS): the
  /// UI, the voice, speech recognition and the native menus at once, and the brain (told now,
  /// and in its prompt from the next start). Returns the brain's new language section. [tell]:
  /// notify the brain (not needed when it asked for the change itself).
  @override
  Future<String> setLanguage(String? code, {bool tell = true}) async {
    code = validLanguage(code);
    store.set('language', code);
    // The native side first: it refreshes the system languages that null resolves to.
    await window.setLanguage(code);
    languageSetting.value = code;
    _speaker.language = speechLanguage;
    await _syncListenerLanguage();
    final section = languagePromptSection(speechLanguage, strings, assistantName: assistantName);
    if (tell) notify('[settings] The user changed $assistantName\'s language.\n$section');
    notifyListeners();
    return section;
  }

  Future<void> _syncListenerLanguage() async {
    if (!_listenerReady) return;
    final seq = ++_langSyncSeq;
    final lang = speechLanguage;
    final installed = models.sttDirIfInstalled(lang);
    try {
      await _listener.setLanguage(lang, modelDir: installed);
    } catch (e) {
      debugPrint('stt language ($lang): $e');
      return;
    }
    if (installed == null && models.hasLanguageStt(lang)) {
      unawaited(() async {
        try {
          final dir = await models.sttForLanguage(lang);
          if (seq == _langSyncSeq && dir != null && _listenerReady) {
            await _listener.setLanguage(lang, modelDir: dir);
          }
        } catch (e) {
          debugPrint('stt model ($lang): $e');
        }
      }());
    }
  }

  @override
  void setVoice(int voice) {
    final v = validVoice(voice);
    if (v == null || v == this.voice) return;
    this.voice = v;
    if (ready) {
      store.set('voice', v == defaultVoice ? null : '$v');
      _speaker.voice = v;
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- wake word

  static List<String> _loadWakeAliases(String? raw, String name) {
    if (raw == null) return WakeWord.defaultAliasesFor(name);
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return List.unmodifiable(
          WakeWord.normalizeAliases(decoded.whereType<String>(), excludeName: name),
        );
      }
    } catch (e) {
      debugPrint('wake aliases load failed: $e');
    }
    return WakeWord.defaultAliasesFor(name);
  }

  @override
  Future<void> setWakeIdentity({required String name, required List<String> aliases}) async {
    final nextName = WakeWord.normalizeName(name);
    final nextAliases = List<String>.unmodifiable(
      WakeWord.normalizeAliases(aliases, excludeName: nextName),
    );
    final nameChanged = nextName != assistantName;
    final aliasesChanged = !listEquals(nextAliases, wakeAliases);
    if (!nameChanged && !aliasesChanged) return;
    assistantName = nextName;
    wakeAliases = nextAliases;
    assistantNameSetting.value = nextName;
    store.set('assistant_name', nextName == defaultAssistantName ? null : nextName);
    final isDefaultAliases =
        WakeWord.isDefaultName(nextName) && listEquals(nextAliases, WakeWord.defaultMinervaAliases);
    store.set('wake_aliases', isDefaultAliases ? null : jsonEncode(nextAliases));
    _wake.configure(name: nextName, aliases: nextAliases);
    await _syncListenerHotwords();
    if (nameChanged) {
      notify(
        '[settings] The user changed the assistant\'s name to "$nextName".\n${identityPromptSection(nextName)}',
      );
    }
    notifyListeners();
  }

  Future<void> _syncListenerHotwords() async {
    if (!_listenerReady) return;
    final seq = ++_hwSyncSeq;
    final hw = Listener.hotwordsFor(assistantName, wakeAliases);
    try {
      await _listener.setHotwords(hw.primary, aliasHotwords: hw.aliases);
    } catch (e) {
      if (seq == _hwSyncSeq) debugPrint('stt hotwords: $e');
    }
  }

  @override
  void setWakeMode(WakeMode mode) {
    if (mode == wakeMode) return;
    wakeMode = mode;
    store.set('wake_mode', mode == defaultWakeMode ? null : mode.name);
    if (mode != WakeMode.auto) {
      _foreignTimer?.cancel();
      _foreignTimer = null;
      _foreign = false;
    }
    debugPrint('wake word mode: ${mode.name}');
    _wakeChanged();
  }

  /// Speaker identification is always on (confirming the owner's voice needs it, and automatic
  /// wake word mode too): the model is downloaded the first time and loaded into the listener. If
  /// it fails, both do nothing.
  Future<void> _startVoiceId() async {
    voiceId = VoiceIdState.loading;
    notifyListeners();
    try {
      await _listener.identifySpeakers(await models.speaker());
      voiceId = _profile.ready ? VoiceIdState.ready : VoiceIdState.enrolling;
    } catch (e) {
      debugPrint('voice id: $e');
      voiceId = VoiceIdState.failed;
    }
    notifyListeners();
  }

  /// Tells who spoke the utterance, over all of it and stretch by stretch ([SpeakerId]), learning
  /// the voices meanwhile: the orb shows how sure it is of the owner, and in automatic mode
  /// another voice turns wake word mode on for [wakeTimeout] minutes. The sighting the
  /// [VoiceGate] keeps, or null when it could not judge the voice (not enrolled yet, too short).
  VoiceSighting? _hearVoice(Utterance e, {bool allowLearn = true}) {
    final v = e.voice;
    if (v == null ||
        !WakeWord.hasWord(e.text) ||
        (voiceId != VoiceIdState.enrolling && voiceId != VoiceIdState.ready)) {
      return null;
    }
    final channel = onPhone ? VoiceChannel.phone : VoiceChannel.mac;
    final learned = _profile.samples + _profile.phoneSamples;
    final now = _clock();
    final id = SpeakerId.identify(
      owner: _profile,
      others: _speakers,
      voice: v,
      windows: e.windows,
      seconds: e.seconds,
      now: now,
      channel: channel,
      learn: allowLearn,
    );
    final phoneTag = _profile.phoneSamples > 0 ? ', phone ${_profile.phoneSamples}' : '';
    debugPrint('voice: ${id ?? 'not judged'} (${e.seconds.toStringAsFixed(1)}s, ${e.windows.length} stretches, '
        '${channel.name}, profile of ${_profile.samples}$phoneTag${allowLearn ? '' : ', no-learn'})');
    if (_profile.ready) voiceId = VoiceIdState.ready;
    if (_profile.samples + _profile.phoneSamples != learned) notifyListeners();
    if (id == null) return null;
    presence.showVoice(VoiceProfile.confidence(id.ownerScore));
    if (id.isOther && wakeMode == WakeMode.auto) _setForeign(true);
    return _gate.heard(id, now);
  }

  /// What to do with what was just said, from its utterance identity ([seen]) or, when the
  /// utterance was too short for a full embedding, from its mid-speech barge-in [probe].
  GateDecision _decideWithProbe(VoiceSighting? seen, VoiceIdentity? probe) {
    if (!_speakerIdReady) return const GateDecision(GateVerdict.take, 3);
    final now = _clock();
    if (seen != null) return _gate.check(seen.identity, now);
    if (probe != null) {
      if (probe.isOther) return _gate.check(probe, now);
      if (probe.isOwner) return const GateDecision(GateVerdict.take, 3);
      if (_gate.othersAround(now)) return const GateDecision(GateVerdict.confirm);
    }
    return _gate.check(null, now);
  }

  /// How a voice turn's speaker is told to the brain ("Ana, level 1, 0.78"; see
  /// [VoiceLevels.promptSection]).
  String _speakerTag(VoiceSighting? seen, int level, {VoiceIdentity? probe}) {
    if (!_speakerIdReady) return 'owner?, level $level, unverified (voice profile not ready)';
    final id = seen?.identity;
    if (id == null) {
      if (probe != null && probe.isOther) {
        return '${probe.label}, level $level, ${probe.score.toStringAsFixed(2)}';
      }
      return '${level == 3 ? 'owner' : 'unknown'}, level $level, too short to judge';
    }
    final mixed = id.mixedWith == null ? '' : ', mixed with ${id.mixedWith}';
    final trusted = id.kind == SpeakerKind.unsure ? ' (trusted: fingerprint a moment ago)' : '';
    return '${id.label}, level $level, ${id.score.toStringAsFixed(2)}$trusted$mixed';
  }

  /// Holds [text] until the owner confirms it; what is said meanwhile joins it.
  void _confirmFirst(String text, Utterance e, VoiceSighting? seen) {
    final held = _held ??= _Held();
    held.texts.add(text);
    final v = e.voice;
    if (seen != null) {
      held.sightings.add(seen);
      if (v != null && seen.identity.mixedWith == null) {
        held.voices.add((v, e.seconds, onPhone ? VoiceChannel.phone : VoiceChannel.mac));
      }
    }
    if (held.texts.length > 1) {
      debugPrint('voice: "$text" joins the order waiting to be confirmed');
      return _heardNothing();
    }
    debugPrint('voice: not sure it is the owner, confirming first');
    _heardNothing();
    _setActivity(strings.confirmIdentityActivity);
    unawaited(_confirm(held));
  }

  Future<void> _confirm(_Held held) async {
    final r = await (checkOwnerForTest?.call() ?? _checkOwner()).timeout(confirmTimeout, onTimeout: () {
      _abandonCheck();
      return AuthResult.cancel;
    });
    if (_held != held) return;
    _held = null;
    if (activity == strings.confirmIdentityActivity) _setActivity('');
    if (r != AuthResult.ok) {
      debugPrint('voice: not confirmed (${r.name}), the order is dropped');
      _say(r == AuthResult.unavailable ? strings.identityNoMethod : strings.identityNotConfirmed,
          lang: appLocale.languageCode);
      return _heardNothing();
    }
    debugPrint('voice: confirmed, the owner\'s');
    final now = DateTime.now();
    _gate.confirmed(held.sightings, now);
    final learned = _profile.samples + _profile.phoneSamples;
    for (final (v, seconds, channel) in held.voices) {
      _profile.confirmed(v, seconds, channel: channel);
    }
    if (_profile.samples + _profile.phoneSamples != learned) debugPrint('voice: learned from the confirmed utterance');
    if (wakeMode == WakeMode.auto && _foreign && !_gate.othersAround(now)) _setForeign(false);
    if (busy) {
      _canDetachActiveTurn ? _detachActiveTurn() : _stopTurn();
      _carry = '';
    }
    _turnSpeechEnd = null;
    _lastLevel = 3;
    _lastSpeaker = 'owner, level 3, confirmed by fingerprint';
    _ask(held.texts.join(' '), level: 3, speaker: _lastSpeaker);
  }

  /// Asks the owner to confirm: on the phone while it is connected (its fingerprint, or its PIN
  /// pad), else Touch ID with the PIN pad as its fallback. ok when they did; unavailable when there
  /// is no way to ask (no fingerprint and no PIN: the order is never taken unconfirmed).
  Future<AuthResult> _checkOwner() async {
    final hasPin = _pin.isSet && !_pin.locked(DateTime.now());
    if (onPhone) return _checkOnPhone(hasPin);
    final l = strings;
    final r = await Biometrics.authenticate(
      title: l.confirmIdentityTitle,
      reason: l.confirmIdentityReason,
      fallback: hasPin ? l.confirmUsePin : null,
      cancel: l.cancel,
    );
    if (r == AuthResult.ok || r == AuthResult.cancel || r == AuthResult.failed) return r;
    if (!hasPin) return AuthResult.unavailable;
    // The PIN pad is in the full view.
    if (_usingMac) await _useMac(false);
    if (window.overlay) await window.show();
    return _askPin();
  }

  Future<AuthResult> _checkOnPhone(bool hasPin) async {
    var wrong = false;
    for (var i = 0; i < _pinTries; i++) {
      final r = await phone?.call('confirm', {'pin': hasPin, 'wrong': wrong}, timeout: confirmTimeout);
      switch (r?['text']) {
        case 'ok':
          return AuthResult.ok;
        case 'none':
          return AuthResult.unavailable;
        case 'pin':
          final pin = r?['pin'];
          if (hasPin && pin is String && await _pin.verify(pin)) return AuthResult.ok;
          if (_pin.locked(DateTime.now())) return AuthResult.failed;
          wrong = true;
        default:
          return AuthResult.cancel;
      }
    }
    return AuthResult.failed;
  }

  /// The PIN on the Mac's screen ([pinPrompt]), up to [_pinTries] times.
  Future<AuthResult> _askPin() async {
    var wrong = false;
    var r = AuthResult.cancel;
    for (var i = 0; i < _pinTries; i++) {
      final entry = _pinEntry = Completer<String?>();
      pinPrompt = PinPrompt(seq: ++_pinSeq, wrong: wrong);
      notifyListeners();
      final pin = await entry.future;
      if (pin == null) break;
      if (await _pin.verify(pin)) {
        r = AuthResult.ok;
        break;
      }
      r = AuthResult.failed;
      if (_pin.locked(DateTime.now())) break;
      wrong = true;
    }
    _pinEntry = null;
    pinPrompt = null;
    notifyListeners();
    return r;
  }

  @override
  void submitPin(String pin) => _endPinEntry(pin);

  @override
  void cancelPin() => _endPinEntry(null);

  void _endPinEntry(String? pin) {
    final e = _pinEntry;
    _pinEntry = null;
    if (e != null && !e.isCompleted) e.complete(pin);
  }

  /// Gives up on the confirmation in progress: the fingerprint prompt and the PIN pad close.
  @override
  void confirmOwner() => unawaited(confirmOwnerNow());

  @override
  bool get canCancelListening =>
      foreignVoice || _userSpeaking || _incomingVoiceActive || _held != null || _confirmingOwner || _flushingMic > 0 || busy;

  /// Exits automatic wake-word (blue) mode and immediately discards any in-progress capture,
  /// pending flush, pending owner confirmation, or active turn without executing what was heard.
  @override
  void cancelListening() {
    final now = DateTime.now();
    _discardSpeechBefore = now;
    if (_flushingMic > 0) _discardFlush = true;
    _resetListener();
    _gate.clearOthers(now);
    _setForeign(false);
    if (_held != null || _confirmingOwner || _pinEntry != null) {
      _held = null;
      _confirmingOwner = false;
      _abandonCheck();
      if (activity == strings.confirmIdentityActivity) _setActivity('');
    }
    _wake.reset();
    _userSpeaking = false;
    _clearSpeechProbeState();
    _clearIncomingVoice();
    _barged = false;
    _carry = '';
    _lastMutedSpeechEnd = null;
    _activeRetryDelay = null;
    _speechHold.clear();
    if (busy) {
      _stopTurn();
    } else if (_speechPaused) {
      _clearPause();
      _stopAudio();
    }
    presence.reset();
    debugPrint('voice: cancelled listening / exited blue mode and discarded capture');
    _updatePresence();
    _drainNotices();
    notifyListeners();
  }

  /// Asks the owner to confirm with their fingerprint/biometric (or PIN) to leave blue mode and
  /// return to owner level 3. True when confirmed.
  @visibleForTesting
  Future<bool> confirmOwnerNow() async {
    if (!foreignVoice || _confirmingOwner || _held != null || _pinEntry != null) return false;
    _confirmingOwner = true;
    _setActivity(strings.confirmIdentityActivity);
    final AuthResult r;
    try {
      r = await (checkOwnerForTest?.call() ?? _checkOwner()).timeout(confirmTimeout, onTimeout: () {
        _abandonCheck();
        return AuthResult.cancel;
      });
    } finally {
      _confirmingOwner = false;
      if (activity == strings.confirmIdentityActivity) _setActivity('');
    }
    if (r == AuthResult.ok) {
      _gate.confirmOwner(DateTime.now());
      _turnLevel = 3;
      _lastLevel = 3;
      _lastSpeaker = 'owner, level 3, confirmed by fingerprint';
      _setForeign(false);
      debugPrint('voice: owner confirmed from blue mode, back to level 3');
      return true;
    }
    if (r == AuthResult.unavailable && ready) {
      _say(strings.identityNoMethod, lang: appLocale.languageCode);
    }
    return false;
  }

  void _abandonCheck() {
    unawaited(Biometrics.cancel());
    phone?.cancelConfirm();
    cancelPin();
  }


  void _setForeign(bool on) {
    _foreignTimer?.cancel();
    _foreignTimer = on ? Timer(Duration(minutes: wakeTimeout), () => _setForeign(false)) : null;
    if (on == _foreign) return;
    _foreign = on;
    debugPrint('wake word: ${on ? 'on, another voice' : 'off, no other voice for $wakeTimeout min'}');
    _wakeChanged();
  }

  void _wakeChanged() {
    presence.wake = wakeActive;
    if (!wakeActive) _wake.reset();
    notifyListeners();
  }

  // ---------------------------------------------------------------- models

  /// Switches the conversation's model, effort or speed: the brain goes on with the same
  /// conversation, at once or when the answer in progress ends. Switching the provider stops the
  /// answer in progress and goes on with that provider's own conversation. While the provider is
  /// out (its usage limit), the conversation stays on a backup until it is back.
  @override
  void setBrainModel(ModelChoice choice) {
    brainModel = choice;
    choice.save(store, 'brain');
    // Picked by hand after signing in again: try it rather than wait.
    if (limits.reason(choice.provider) == LimitReason.signIn) limits.clear(choice.provider);
    _runBrainOn(limits.pick(brainChain, unavailable: unavailableProviders));
    notifyListeners();
  }

  @override
  void setBrainFallbacks(List<ModelChoice> fallbacks) {
    brainFallbacks = List.unmodifiable(fallbacks);
    saveFallbacks(store, 'brain', fallbacks);
    if (!_brain.busy) _runBrainOn(limits.pick(brainChain, unavailable: unavailableProviders));
    notifyListeners();
  }

  Future<_BrainMcpPair> _createAndStartMcpPair() async {
    final tools = brainTools(providers);
    final holder = _BrainSlotHolder();
    DisplayMcpServer server({bool loader = false}) => DisplayMcpServer(
          tools: tools,
          // Nothing the brain gets back carries a stored secret.
          handler: (name, args) async {
            final slot = holder.slot;
            if (slot == null) return const ToolResult.error('error: brain session is not ready');
            return vault.scrubResult(await _handleToolForSlot(slot, name, args));
          },
          onCall: (name) {
            if (!(holder.slot?.detached ?? false)) _setActivity('');
          },
          toJpeg: ToolImages.jpeg,
          deferred: ToolCatalog.deferredOf(tools),
          loader: loader,
        );
    final mcp = server();
    final mcpLoader = server(loader: true);
    await mcp.start();
    await mcpLoader.start();
    return _BrainMcpPair(mcp: mcp, mcpLoader: mcpLoader, holder: holder);
  }

  Future<_BrainMcpPair> _ensureSpareMcpPair() {
    final readySpare = _spareMcpPair;
    if (readySpare != null) return Future.value(readySpare);
    final inflight = _spareMcpFuture;
    if (inflight != null) return inflight;
    final future = _createAndStartMcpPair().then((pair) {
      if (_disposed) {
        unawaited(pair.stop());
      } else {
        _spareMcpPair = pair;
      }
      _spareMcpFuture = null;
      return pair;
    }, onError: (Object e, StackTrace st) {
      _spareMcpFuture = null;
      Error.throwWithStackTrace(e, st);
    });
    _spareMcpFuture = future;
    return future;
  }

  void _installActiveSlot(BrainSession session, _BrainMcpPair mcpPair, {ModelChoice? choice, String? sessionId}) {
    final modelChoice = choice ?? activeBrainModel;
    final slot = _BrainSlot(
      provider: modelChoice.provider,
      choice: modelChoice,
      mcpPair: mcpPair,
      sessionId: sessionId ?? session.currentSessionId,
    )..session = session;
    mcpPair.holder.slot = slot;
    _activeSlot = slot;
    _brain = session;
    _brainSub?.cancel();
    _brainSub = session.events.listen((e) => _onBrainForSlot(slot, e));
  }

  /// Runs the conversation on [choice]: on another provider, the answer in progress stops and
  /// that provider's own conversation goes on; else the model, effort or speed change.
  void _runBrainOn(ModelChoice choice) {
    final from = activeBrainModel;
    activeBrainModel = choice;
    if (choice.provider != from.provider) {
      debugPrint('brain: ${from.provider.name} → ${choice.provider.name}');
      _pendingFork = null;
      _pendingAfterCompaction = null;
      if (_brain.busy) _stopTurn();
      _brainSub?.cancel();
      _brain.dispose();
      final pair = _activeSlot!.mcpPair;
      _installActiveSlot(_newBrain(mcpPair: pair), pair, choice: choice);
      if (_activeTurn != null) _activeSlot?.turn = _activeTurn;
      _switchNote =
          '[note] This conversation was on ${from.provider.agent} until now and moved to '
          '${choice.provider.agent}${limits.out(from.provider) == null ? '' : ' (${from.provider.label} is out: usage limit or sign-in)'}. '
          'You do not have what was said there: the history tools have it.';
      unawaited(_brain.start().catchError((Object e) => debugPrint('brain start failed: $e')));
    } else {
      final r = choice.resolve(_catalogs[choice.provider]);
      _brain.reconfigure(model: r.model, effort: r.effort, fast: r.fast);
    }
  }

  /// How Claude Code loads a deferred tool, for the prompt's catalog.
  static const _toolSearchHint =
      'load one with ToolSearch, query "select:mcp__minerva__<name>", then call it';

  /// The conversation's session on [activeBrainModel]'s provider. Each provider keeps its own
  /// conversation, resumed from its id in the store (or forked from [forkFromSessionId]).
  BrainSession _newBrain({
    required _BrainMcpPair mcpPair,
    String? forkFromSessionId,
    ModelChoice? forChoice,
  }) {
    final choice = forChoice ?? activeBrainModel;
    final key = choice.provider == BrainProvider.claude ? 'brain_session' : 'brain_session.${choice.provider.name}';
    final r = choice.resolve(_catalogs[choice.provider]);
    final prompt = buildSystemPrompt(
      [
        languagePromptSection(speechLanguage, strings, assistantName: assistantName),
        MemoryTools.promptSection(store),
        SkillTools.promptSection(_skillsDir),
        projects.promptSection(statuses: {
          for (final e in store.projectStatuses().entries) e.key: e.value.status,
        }),
        webhooks?.promptSection() ?? '',
        telegram?.promptSection() ?? '',
        externalMcp.promptSection(),
        _levels.promptSection(),
        // Codex has no tool search: it gets every tool upfront.
        switch (choice.provider) {
          BrainProvider.claude => ToolCatalog.promptSection(brainTools(providers), _toolSearchHint),
          BrainProvider.antigravity => ToolCatalog.promptSection(brainTools(providers), DisplayMcpServer.loaderHint),
          BrainProvider.codex => '',
          BrainProvider.omlx => ToolCatalog.promptSection(brainTools(providers), DisplayMcpServer.loaderHint),
        },
      ],
      assistantName: assistantName,
    );
    final mcpUrl = choice.provider == BrainProvider.antigravity ? mcpPair.mcpLoader.url : mcpPair.mcp.url;
    final sessionId = forkFromSessionId != null ? null : store.get(key);
    void onSessionId(String id) {
      if (mcpPair.holder.slot?.detached ?? false) return;
      mcpPair.holder.slot?.sessionId = id;
      store.set(key, id);
    }

    final testFactory = createBrainForTest;
    if (testFactory != null) {
      return testFactory(
        provider: choice.provider,
        model: r.model,
        effort: r.effort,
        fast: r.fast,
        describe: true,
        systemPrompt: prompt,
        mcpUrl: mcpUrl,
        workDir: '${store.dir}/brain',
        sessionId: sessionId,
        onSessionId: onSessionId,
        forkFromSessionId: forkFromSessionId,
        allowCrashRetry: true,
        fileTools: false,
        toolSearch: true,
        autocompact: '100k',
        replayUserMessages: true,
      );
    }
    return BrainSession.create(
      provider: choice.provider,
      model: r.model,
      effort: r.effort,
      fast: r.fast,
      describe: true,
      systemPrompt: prompt,
      mcpUrl: mcpUrl,
      toolSearch: true,
      replayUserMessages: true,
      workDir: '${store.dir}/brain',
      sessionId: sessionId,
      forkFromSessionId: forkFromSessionId,
      onSessionId: onSessionId,
      omlxConfig: choice.provider == BrainProvider.omlx ? _omlxConfig() : null,
      tools: choice.provider == BrainProvider.omlx ? mcpPair.mcpLoader.listed : const [],
      toolHandler: choice.provider == BrainProvider.omlx ? mcpPair.mcpLoader.invokeTool : null,
      toJpeg: ToolImages.jpeg,
      omlxSessionsDir: '${store.dir}/omlx_sessions',
    );
  }

  /// Switches the model, effort or speed of workers started from now on.
  @override
  void setWorkerModel(ModelChoice choice) {
    workerModel = choice;
    choice.save(store, 'workers');
    _applyWorkerModel();
    notifyListeners();
  }

  @override
  void setWorkerFallbacks(List<ModelChoice> fallbacks) {
    workerFallbacks = List.unmodifiable(fallbacks);
    saveFallbacks(store, 'workers', fallbacks);
    _applyWorkerModel();
    notifyListeners();
  }

  /// Switches the model, effort or speed of computer-use workers started from now on.
  @override
  void setComputerModel(ModelChoice choice) {
    computerModel = choice;
    choice.save(store, 'computer');
    _applyWorkerModel();
    notifyListeners();
  }

  @override
  void setComputerFallbacks(List<ModelChoice> fallbacks) {
    computerFallbacks = List.unmodifiable(fallbacks);
    saveComputerFallbacks(store, fallbacks);
    _applyWorkerModel();
    notifyListeners();
  }

  void _applyWorkerModel() => workers
    ..chain = fallbackChain(workerModel, workerFallbacks)
    ..computerChain = fallbackChain(computerModel, computerFallbacks);

  /// The brain (re)started: keep its model list, and (Claude Code) note whether the account can
  /// use fast mode.
  void _described(Described e) {
    final c = e.catalog;
    if (c != null && c.all.isNotEmpty) _saveCatalog(c);
    if (c?.provider != BrainProvider.claude) return notifyListeners();
    final info = e.info;
    // At start Claude Code reports fast mode as asked for; whether the account can use it shows
    // after the first request (FastModeState). Only a reason other than "not asked for" counts.
    final reason = info['fast_mode_disabled_reason'] as String?;
    if (info['fast_mode_state'] != 'on' && reason != null && reason != 'sdk_opt_in_required') {
      fastUnavailable = reason;
    }
    notifyListeners();
  }

  void _saveCatalog(ModelCatalog c) {
    _catalogs[c.provider] = c..save(store);
    unavailableProviders.remove(c.provider);
    _applyWorkerModel();
  }

  String? _lastOmlxFingerprint;

  OmlxConfig? _omlxConfig() => OmlxConfig.resolve(vault: vault, store: store);

  void _onOmlxVaultChange() {
    if (_disposed || !ready) return;
    final next = _omlxConfig()?.fingerprint;
    if (next == _lastOmlxFingerprint) return;
    _lastOmlxFingerprint = next;
    unawaited(_listOmlxModels());
  }

  Future<void> _listOmlxModels() async {
    final cfg = _omlxConfig();
    if (cfg == null) {
      unavailableProviders.add(BrainProvider.omlx);
      notifyListeners();
      return;
    }
    await _listModels(BrainProvider.omlx, () => OmlxSession.listModels(cfg));
  }

  /// The models of Antigravity, Codex or oMLX, for the pickers, whatever the conversation runs on.
  Future<void> _listModels(BrainProvider provider, Future<ModelCatalog?> Function() list) async {
    final c = await list();
    if (c != null && c.all.isNotEmpty) {
      _saveCatalog(c);
    } else if (_catalogs[provider] == null) {
      unavailableProviders.add(provider);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- phone remote

  String get _relay =>
      DevEnv.relay() ?? store.get('remote_relay') ?? RemoteProtocol.defaultRelay;

  /// Opens the pairing room the QR code points to: a one-time key, valid while the pairing
  /// dialog is open ([closePairing]); the phone that joins it is allowed or refused here.
  PairingHost openPairing() {
    final p = pairingHost ??= PairingHost(relay: _relay, onPaired: _phonePaired);
    p.addListener(notifyListeners);
    return p;
  }

  Future<void> closePairing() async {
    final p = pairingHost;
    pairingHost = null;
    if (p == null) return;
    p.removeListener(notifyListeners);
    await p.close();
  }

  /// The user allowed a phone: the phone link moves to its new room before the phone gets the
  /// key (the phone paired before can no longer connect).
  Future<void> _phonePaired(String key, String platform) async {
    await _stopPhone();
    await phoneKeys.paired(key, platform);
    _startPhone();
    notifyListeners();
  }

  /// Forgets the paired phone: its key no longer opens anything.
  Future<void> forgetPhone() async {
    await _stopPhone();
    await phoneKeys.forget();
    notifyListeners();
  }

  Future<void> _stopPhone() async {
    final old = phone;
    if (old == null) return;
    if (old.active) {
      old.active = false;
      _phoneLeft();
    }
    phone = null;
    await old.close();
  }

  /// The phone saved the key that replaces one shown in a QR code: both move to the new room.
  Future<void> _phoneRekeyed() async {
    final k = await phoneKeys.finishRekey();
    if (k == null) return;
    await _stopPhone();
    _startPhone();
  }

  void _startPhone() {
    final p = phone = PhoneHost(relay: _relay, key: phoneKeys.key!, playRate: _speaker.sampleRate, log: _displayLog)
      ..onMic = _onPhoneMic
      ..onEvent = _onDisplayEvent
      // The phone already cleared its own display.
      ..onHome = _clearDisplay
      ..onVault = _onVaultSubmission
      ..onSettings = _onPhoneSettings
      ..onConfirmOwner = confirmOwner
      ..onCancelListening = cancelListening
      ..onMicMute = setMicMuted
      ..onTodoDone = ((id, done) => todos.setDone(id, done: done))
      ..onProactiveLaunch = ((id) => unawaited(launchProactiveProposal(id)))
      ..onProactiveDismiss = dismissProactiveProposal
      ..onProactiveTrigger = ((project) => unawaited(triggerProactiveNow(project: project)))
      ..onProjectViewOpen = ((id) => unawaited(openProjectView(id, pushToPhone: false)))
      ..onProjectViewDismiss = dismissProjectView

      ..onIdle = _onAudioIdle
      ..onRekeyed = (() => unawaited(_phoneRekeyed()))
      ..onJoin = _phoneJoined
      ..onLeave = _phoneLeft;
    p.addListener(notifyListeners);
  }

  void _phoneJoined() {
    final p = phone;
    if (p != null && p.canRekey) {
      final k = phoneKeys.startRekey();
      if (k != null) p.rekey(k);
    }
    // The Mac goes quiet: its voice stops, its mic is released, the phone takes over, and the
    // window shrinks to the orb.
    _clearPause();
    _userSpeaking = false;
    _clearSpeechProbeState();
    unawaited(audio.stop());
    _usingMac = false;
    unawaited(window.setOverlay(true));
    _syncAudio();
    _syncOutput();
    _listener.reset();
    _pushState();
    _pushProjects();
    _projectsTick?.cancel();
    _projectsTick = Timer.periodic(const Duration(seconds: 30), (_) => _pushProjects());
    _updatePresence();
    notifyListeners();
  }

  void _phoneLeft() {
    phoneKeys.cancelRekey();
    _projectsTick?.cancel();
    _projectsTick = null;
    _projectsSoon?.cancel();
    _projectsSoon = null;
    unawaited(window.setOverlay(false));
    _clearPause();
    _userSpeaking = false;
    _clearSpeechProbeState();
    _syncAudio();
    _syncOutput();
    _listener.reset();
    // Bring the display back to the Mac as the phone had it.
    display.reset();
    _displayLog.replay((name, args) => display.callTool(name, args));
    _updatePresence();
    _drainNotices();
    notifyListeners();
  }

  Future<void> _audioSync = Future.value();

  /// The Mac's own mic and speaker run only while its window is open and no phone is connected
  /// (and never with MINERVA_NO_MIC set, for test instances next to people).
  void _syncAudio() {
    _audioSync = _audioSync.then((_) async {
      final want = window.open && !onPhone && Platform.environment['MINERVA_NO_MIC'] == null;
      if (want == audio.running) return;
      try {
        if (want) {
          debugPrint('audio: ${await audio.start(playRate: _speaker.sampleRate)}');
        } else {
          await audio.shutdown();
          debugPrint('audio: off (window closed or phone connected)');
        }
      } catch (e) {
        debugPrint('audio ${want ? 'start' : 'shutdown'} failed: $e');
      }
      if (!onPhone) _listener.reset();
      _updatePresence();
    });
  }

  void _onPhoneMic(Float32List samples) {
    if (_muted) return;
    _observeIncomingVoice(samples);
    final hook = addListenerAudioForTest;
    if (hook != null) {
      hook(samples);
    } else if (_listenerReady) {
      _listener.add(samples);
    }
  }

  void _onAudioIdle() {
    _speechTracker.onIdle();
    if (_speechPaused && _pausedAudio.isEmpty && _pendingTts == 0 && !(ready && _brain.busy)) {
      _clearPause();
    }
    _updatePresence();
    _drainNotices();
  }

  void _pushState() {
    final p = phone;
    if (p == null || !p.active) return;
    p.pushState({
      // Counts the wake word's cues: the phone's orb flashes when it changes.
      'cue': presence.cueSeq,
      'mode': presence.mode.name,
      'activity': activity,
      'heard': lastHeard,
      'jobs': backgroundJobs,
      // Ids of the running workers, for the orb's satellites.
      'workers': ready ? workers.runningIds.toList() : const <int>[],
      'muted': _muted,
      'mic_muted': _micMuted,
      'wake': wakeActive,
      'foreign': foreignVoice,
      'can_cancel': canCancelListening,
      'proactive_generating': _generatingProactive.value,
      'proactive_generating_project': _generatingProactiveProject.value,
      'active_project_view': _activeProjectView?.id,
      // How sure the last judged utterance was the owner's, for the orb's gauge (n: shown again).
      'voice': {'c': presence.voiceConfidence, 'n': presence.voiceSeq},
    });
  }

  /// Sends the settings to the phone (it shows them, and changes them through [_onPhoneSettings]).
  void _pushSettings() {
    final p = phone;
    if (p == null || !p.active || !ready) return;
    p.pushSettings({
      'brain': brainModel.toJson(),
      'workers': workerModel.toJson(),
      'computer': computerModel.toJson(),
      'brain_fallbacks': [for (final f in brainFallbacks) f.toJson()],
      'worker_fallbacks': [for (final f in workerFallbacks) f.toJson()],
      'computer_fallbacks': [for (final f in computerFallbacks) f.toJson()],
      'active_brain': activeBrainModel.toJson(),
      'limits': {
        for (final e in limits.all().entries)
          e.key.name: {'until': e.value.until.millisecondsSinceEpoch, 'reason': e.value.reason.name},
      },
      'catalogs': {for (final e in _catalogs.entries) e.key.name: e.value.toJson()},
      // Claude's alone, as phone apps from before there was a choice of provider read it.
      'catalog': _catalogs[BrainProvider.claude]?.toJson(),
      'unavailable': [for (final p in unavailableProviders) p.name],
      'fast_unavailable': fastUnavailable,
      'language': languageSetting.value,
      'voice': voice,
      'assistant_name': assistantName,
      'wake_aliases': wakeAliases,
      'wake_mode': wakeMode.name,
      'recent_heard': _recentHeard,
      'telegram_proactive': telegramProactive,
    });
  }

  /// Sends the providers' plan usage to the phone, for its usage rings.
  void _pushUsage() {
    final p = phone;
    if (p == null || !p.active || !ready) return;
    p.pushUsage([for (final u in usage.shown) u.toJson()]);
  }

  /// Sends the projects and workers board to the phone, for its projects page.
  void _pushProjects() {
    _projectsSoon?.cancel();
    _projectsSoon = null;
    final p = phone;
    if (p == null || !p.active || !ready) return;
    try {
      p.pushProjects(SentProjects.message(
        workers.projectsBoard(limit: 60),
        workers.adHocBoard(recent: const Duration(minutes: 30), limit: 12),
        todos: todos.openGeneric(),
        proposals: _pendingProposals.value,
      ));
    } catch (e) {
      debugPrint('could not send the projects to the phone: $e');
    }
  }

  /// The workers changed: the board goes to the phone within a second (progress notes come in
  /// bursts).
  void _pushProjectsSoon() {
    final p = phone;
    if (p == null || !p.active) return;
    _projectsSoon ??= Timer(const Duration(seconds: 1), _pushProjects);
  }

  /// The user changed settings on the phone: the same as changing them here.
  void _onPhoneSettings(Map<String, dynamic> m) {
    if (!ready) return;
    final brain = ModelChoice.fromJson(m['brain']);
    if (brain != null && brain != brainModel) setBrainModel(brain);
    final workers = ModelChoice.fromJson(m['workers']);
    if (workers != null && workers != workerModel) setWorkerModel(workers);
    final brainBackups = fallbacksFromJson(m['brain_fallbacks']);
    if (brainBackups != null && !listEquals(brainBackups, brainFallbacks)) setBrainFallbacks(brainBackups);
    final workerBackups = fallbacksFromJson(m['worker_fallbacks']);
    if (workerBackups != null && !listEquals(workerBackups, workerFallbacks)) setWorkerFallbacks(workerBackups);
    final computer = ModelChoice.fromJson(m['computer']);
    if (computer != null && computer != computerModel) setComputerModel(computer);
    final computerBackups = fallbacksFromJson(m['computer_fallbacks']);
    if (computerBackups != null && !listEquals(computerBackups, computerFallbacks)) {
      setComputerFallbacks(computerBackups);
    }
    if (m.containsKey('language')) {
      final code = m['language'] is String ? m['language'] as String : null;
      if (validLanguage(code) != languageSetting.value) unawaited(setLanguage(code));
    }
    final v = validVoice((m['voice'] as num?)?.toInt());
    if (v != null && v != voice) setVoice(v);
    if (m.containsKey('wake_mode')) {
      final mode = WakeMode.values.where((v) => v.name == m['wake_mode']).firstOrNull;
      if (mode != null && mode != wakeMode) setWakeMode(mode);
    }
    if (m.containsKey('assistant_name') || m.containsKey('wake_aliases')) {
      final nextName = m['assistant_name'] is String
          ? WakeWord.normalizeName(m['assistant_name'] as String)
          : assistantName;
      final nextAliases = m['wake_aliases'] is List
          ? WakeWord.normalizeAliases((m['wake_aliases'] as List).whereType<String>(), excludeName: nextName)
          : wakeAliases;
      if (nextName != assistantName || !listEquals(nextAliases, wakeAliases)) {
        unawaited(setWakeIdentity(name: nextName, aliases: nextAliases));
      }
    }
    if (m['telegram_proactive'] is bool) {
      setTelegramProactive(m['telegram_proactive'] as bool);
    }
  }

  @override
  void notifyListeners() {
    _pushState();
    _pushSettings();
    _pushUsage();
    super.notifyListeners();
  }

  /// Minerva is muted while nobody can hear the Mac: its output muted or at volume 0 (not while a
  /// phone is connected: it speaks there). Muted, the mic is off and what she would say is held,
  /// or written on Telegram ([_ask]).
  void _syncOutput() {
    final m = window.outputSilent && !onPhone;
    if (m == _muted) return;
    debugPrint('mute: ${m ? 'on' : 'off'} (Mac output ${window.outputSilent ? 'silent' : 'audible'})');
    _muted = m;
    presence.muted = m;
    if (m) {
      if (_speechPaused) {
        _clearPause();
        _stopAudio();
      }
      if (_listenerReady || flushListenerForTest != null) unawaited(_flushListener());
    }
    _updatePresence();
    if (!m) _drainNotices();
    notifyListeners();
  }

  Future<void> _flushListener() {
    final hook = flushListenerForTest;
    if (hook != null) return hook();
    if (_listenerReady) return _listener.flush();
    return Future.value();
  }

  void _resetListener() {
    final hook = resetListenerForTest;
    if (hook != null) {
      hook();
      return;
    }
    if (_listenerReady) _listener.reset();
  }

  void _setListenerVadOnly(bool vadOnly) {
    final hook = setVadOnlyForTest;
    if (hook != null) {
      hook(vadOnly);
      return;
    }
    if (_listenerReady) _listener.setVadOnly(vadOnly);
  }

  /// Mutes or unmutes only the microphone (does not enter output-muted [muted] mode: TTS,
  /// workers, routines, webhooks and display keep speaking normally).
  ///
  /// When muting while speech is in progress, any audio buffered in the VAD is flushed and sent
  /// through STT instead of being discarded; if nothing was being said, nothing is sent.
  /// Afterwards the mic stays open for VAD only (no STT, no commands) so Minerva waits for
  /// silence before speaking and pauses/resumes if someone talks over her.
  void setMicMuted(bool m) {
    if (m == _micMuted) {
      // The phone flips its own state at once: if it was stale, it gets the real one back.
      _pushState();
      return;
    }
    debugPrint('mic mute: ${m ? 'on' : 'off'}');
    _micMuted = m;
    presence.micMuted = m;
    // Keep echo-cancelled capture running for VAD-only polite mode; only the menu bar UI
    // reflects mic mute.
    unawaited(window.setMicMuted(m));
    if (m) {
      _lastMutedSpeechEnd = null;
      _activeRetryDelay = null;
      if (!_playing || _speechPaused) presence.reset();
      if (_listenerReady || flushListenerForTest != null) {
        _flushingMic++;
        final flush = _flushListener();
        // Queued strictly after flush in the listener isolate: subsequent frames run VAD only.
        _setListenerVadOnly(true);
        unawaited(_flushMicMute(flush));
      } else {
        _setListenerVadOnly(true);
        _wake.reset();
        if (_userSpeaking) {
          _userSpeaking = false;
          _clearSpeechProbeState();
          _barged = false;
          _carry = '';
          _speechHold.userStopped(muted: true);
        }
        _drainNotices();
      }
    } else {
      _lastMutedSpeechEnd = null;
      _activeRetryDelay = null;
      _setListenerVadOnly(false);
      if (_flushingMic == 0) {
        if (_userSpeaking) {
          _userSpeaking = false;
          _clearSpeechProbeState();
        }
        if (_speechPaused) _resumeSpeech();
        if (_speechHold.holding) {
          wakeActive ? _speechHold.userStopped() : _speechHold.flush();
        }
        _drainNotices();
      }
    }
    _updatePresence();
    notifyListeners();
  }

  Future<void> _flushMicMute(Future<void> flush) async {
    try {
      await flush;
    } finally {
      _flushingMic--;
      if (!_disposed && _flushingMic == 0) {
        _discardFlush = false;
        if (_micMuted) {
          _wake.reset();
          if (_userSpeaking) _heardNothing();
        }
        _drainNotices();
      }
    }
  }

  @override
  void toggleMicMute() => setMicMuted(!_micMuted);

  // ---------------------------------------------------------------- input

  static final _trimHeard = RegExp(r'''^[\s,.;:!?…\-–—"'“”‘’«»¿¡()]+|[\s,.;:!?…\-–—"'“”‘’«»¿¡()]+$''');
  static final _heardSpaces = RegExp(r'\s+');

  void _recordRecentHeard(String raw) {
    final clean = raw.replaceAll(_trimHeard, '').replaceAll(_heardSpaces, ' ').trim();
    if (clean.isEmpty || !WakeWord.hasWord(clean) || clean.length > WakeWord.maxEntryLength) return;
    if (clean.split(' ').length > 4) return;
    final key = WakeWord.fold(clean);
    _recentHeard.removeWhere((item) => WakeWord.fold(item) == key);
    _recentHeard.insert(0, clean);
    if (_recentHeard.length > 6) _recentHeard.removeRange(6, _recentHeard.length);
  }

  void _onMic(Float32List samples) {
    if (_muted || onPhone) return;
    _observeIncomingVoice(samples);
    final hook = addListenerAudioForTest;
    if (hook != null) {
      hook(samples);
    } else if (_listenerReady) {
      _listener.add(samples);
    }
    if (!_micMuted && !audio.isPlaying) presence.addAudio(samples, 16000);
  }

  /// Tracks live incoming voice energy while Minerva is not playing so TTS playback pre-checks
  /// catch ongoing speech immediately without waiting for Silero VAD's 250 ms onset + isolate hop.
  void _observeIncomingVoice(Float32List samples) {
    if (_playing || _ignoredSpeechActive) {
      _incomingOnsetSamples = 0;
      return;
    }
    _micNoiseGate.process(samples, speechActive: _someoneSpeaking);
    final rms = NoiseFloorGate.rmsOf(samples);
    final openThresh = math.max(incomingVoiceThreshold, _micNoiseGate.openThreshold);
    final closeThresh = math.max(incomingVoiceThreshold * 0.6, _micNoiseGate.closeThreshold);

    if (_incomingVoiceActive) {
      if (rms >= closeThresh) _armIncomingVoiceSilenceTimer();
      return;
    }
    if (rms >= openThresh) {
      _incomingOnsetSamples += samples.length;
      if (_incomingOnsetSamples >= _incomingOnsetTargetSamples) {
        _incomingOnsetSamples = 0;
        _incomingVoiceActive = true;
        _lastMutedSpeechEnd = null;
        _speechHold.userStarted();
        _resumeTimer?.cancel();
        _resumeTimer = null;
        _armIncomingVoiceSilenceTimer();
      }
    } else if (_incomingOnsetSamples > 0 && rms < closeThresh) {
      _incomingOnsetSamples = 0;
    }
  }

  void _armIncomingVoiceSilenceTimer() {
    _incomingVoiceSilenceTimer?.cancel();
    _incomingVoiceSilenceTimer = Timer(incomingVoiceEndSilence, _onIncomingVoiceEnded);
  }

  void _clearIncomingVoice() {
    _incomingOnsetSamples = 0;
    _incomingVoiceActive = false;
    _incomingVoiceSilenceTimer?.cancel();
    _incomingVoiceSilenceTimer = null;
  }

  void _onIncomingVoiceEnded() {
    _incomingVoiceSilenceTimer = null;
    if (!_incomingVoiceActive) return;
    _incomingVoiceActive = false;
    if (_userSpeaking) return;
    if (_micMuted || _speechPaused || _speechHold.holding) {
      final delay = _activeRetryDelay = nextRetrySilence();
      if (_micMuted) _lastMutedSpeechEnd = DateTime.now();
      if (_speechHold.holding) {
        _speechHold.userStopped(wait: (!_micMuted && wakeActive) ? speechSilence : delay);
      }
      _scheduleResumeIfPaused(wait: delay);
      _updatePresence();
      _drainNotices();
      notifyListeners();
    }
  }

  void _onHeard(HeardEvent e) {
    if (_discardFlush && _flushingMic > 0) {
      if (e is SpeechDropped || e is Utterance) _heardNothing();
      return;
    }
    if (_micMuted && _flushingMic == 0) {
      switch (e) {
        case SpeechStarted():
          _userSpeaking = true;
          _clearSpeechProbeState();
          _lastMutedSpeechEnd = null;
          _speechHold.userStarted();
          _resumeTimer?.cancel();
          _resumeTimer = null;
          if (speaking && !_telegramTurn) _pauseSpeech();
          _updatePresence();
          notifyListeners();
        case SpeechVoice():
          break;
        case SpeechDropped():
        case Utterance():
          // Mic is muted: never dispatch commands, only track end of room speech so held or
          // paused speech can proceed once silence + randomized backoff returns.
          _userSpeaking = false;
          _clearIncomingVoice();
          final delay = _activeRetryDelay = nextRetrySilence();
          _lastMutedSpeechEnd = DateTime.now();
          _speechHold.userStopped(wait: delay);
          _scheduleResumeIfPaused(wait: delay);
          _updatePresence();
          _drainNotices();
          notifyListeners();
      }
      return;
    }
    switch (e) {
      case SpeechStarted():
        _userSpeaking = true;
        _clearSpeechProbeState();
        _speechHold.userStarted();
        // A Telegram answer is not spoken: nothing to talk over (a real utterance takes over below).
        // When speaker ID is ready, defer barge-in until SpeechVoice (or Utterance) confirms an
        // authorized speaker so level-0 / background voices do not cut Minerva off.
        final interrupts = WakeWord.interrupts(wakeActive: wakeActive, busy: busy, speaking: speaking);
        if (interrupts && !_barged && !_telegramTurn) {
          if (_shouldDeferBargeIn) {
            _bargeInDeferred = true;
            debugPrint('voice: deferring barge-in until speaker is verified');
          } else if (_canDetachActiveTurn) {
            _detachBargeInPending = true;
            if (speaking || _speechHold.holding) _silenceAudioForDetach();
            debugPrint('voice: turn passed ${turnDetachAfter.inSeconds}s; deferring detach until utterance');
          } else if (_isCompactingPastThreshold) {
            _detachBargeInPending = true;
            if (speaking || _speechHold.holding) _silenceAudioForDetach();
            debugPrint('voice: turn is compacting past ${turnDetachAfter.inSeconds}s; waiting for compaction before detach');
          } else {
            _bargeIn();
          }
        }
      case SpeechVoice():
        if (!_userSpeaking || !_speakerIdReady) return;
        final channel = onPhone ? VoiceChannel.phone : VoiceChannel.mac;
        final probe = SpeakerId.identifyBargeIn(
          owner: _profile,
          others: _speakers,
          voice: e.voice,
          seconds: e.seconds,
          channel: channel,
        );
        if (probe == null) return;
        _lastSpeechProbe = probe;
        if (!busy || _barged || _telegramTurn) return;
        if (!WakeWord.interrupts(wakeActive: wakeActive, busy: busy, speaking: speaking)) return;
        final decision = _gate.check(probe, _clock());
        if (decision.verdict == GateVerdict.take) {
          _bargeInDeferred = false;
          _ignoredSpeechActive = false;
          if (_canDetachActiveTurn || _isCompactingPastThreshold) {
            _detachBargeInPending = true;
            if (speaking || _speechHold.holding) _silenceAudioForDetach();
            debugPrint('voice: authorized speech past ${turnDetachAfter.inSeconds}s; deferring detach until utterance');
          } else {
            debugPrint('voice: barge-in verified ($probe, ${e.seconds.toStringAsFixed(2)}s)');
            _bargeIn();
          }
        } else {
          if (decision.verdict == GateVerdict.ignore) _ignoredSpeechActive = true;
          debugPrint('voice: barge-in blocked ($probe -> ${decision.verdict.name}, ${e.seconds.toStringAsFixed(2)}s)');
        }
      case SpeechDropped():
        _heardNothing();
      case Utterance():
        final discardBefore = _discardSpeechBefore;
        if (discardBefore != null && !e.speechEnd.isAfter(discardBefore)) {
          debugPrint('voice: discarded cancelled utterance ("${e.text}")');
          return _heardNothing();
        }
        _userSpeaking = false;
        _clearIncomingVoice();
        final utteranceDelay = _activeRetryDelay = nextRetrySilence();
        _speechHold.userStopped(wait: (!_micMuted && wakeActive) ? speechSilence : utteranceDelay);
        final wasBargeIn = _barged;
        final wasDeferred = _bargeInDeferred;
        final wasDetachPending = _detachBargeInPending;
        final lastProbe = _lastSpeechProbe;
        _barged = false;
        _clearSpeechProbeState();
        // Speech heard over Minerva's voice is judged without learning (it may carry residual echo).
        final overSpeech = speaking && !wasBargeIn;
        final seen = !overSpeech || _speakerIdReady ? _hearVoice(e, allowLearn: !overSpeech) : null;
        final decision = _decideWithProbe(seen, lastProbe);
        final keepCarryOnEmpty = wasBargeIn && e.text.isEmpty && _carry.isNotEmpty && seen == null;
        if (decision.verdict == GateVerdict.ignore && !keepCarryOnEmpty) {
          // A voice that may not talk to Minerva (level 0): nothing happens, not even the wake
          // word's cue.
          debugPrint('voice: ignored ${e.seconds.toStringAsFixed(1)}s ("${e.text}")'
              '${wasBargeIn ? ', her voice stopped' : ''}');
          return _heardNothing();
        }
        var said = e.text;
        _recordRecentHeard(said);
        // The configured wake word was said: the orb flashes and a short beep sounds instead of the tick.
        final named = _wake.stripText(said) != null;
        final speechStart = e.speechEnd.subtract(Duration(microseconds: (e.seconds * 1000000).round()));
        if (wakeActive) {
          // Only what begins with the wake word (or follows it alone) is for the assistant, also
          // after it stopped its voice.
          final rest = _wake.take(said, _clock(), speechStart: speechStart);
          if (rest == null) {
            debugPrint('wake word: ignored ${e.seconds.toStringAsFixed(1)}s ("$said")'
                '${wasBargeIn ? ', voice stopped' : ''}');
            return _heardNothing();
          }
          if (rest.isNotEmpty && rest != said) debugPrint('wake word: "$said"');
          final wakeOnly = rest.isEmpty && said.isNotEmpty;
          if (busy && !wasBargeIn) {
            if (decision.verdict == GateVerdict.take) {
              if (wakeOnly && (_canDetachActiveTurn || _isCompactingPastThreshold)) {
                // Do not stop or detach on the wake word alone; wait for the actual command.
              } else if (_canDetachActiveTurn) {
                _detachActiveTurn();
              } else if (_isCompactingPastThreshold) {
                if (!wakeOnly) {
                  final level = decision.level;
                  final speaker = _speakerTag(seen, level, probe: lastProbe);
                  _pendingAfterCompaction = (
                    text: rest,
                    telegram: false,
                    notice: false,
                    level: level,
                    speaker: speaker,
                  );
                  _lastText = rest;
                  lastHeard = rest;
                  _wakeCue();
                  _updatePresence();
                  notifyListeners();
                  return;
                }
              } else {
                _stopTurn(bargeIn: speaking || _speechHold.holding);
              }
            } else if (seen == null || rest.isEmpty) {
              debugPrint('wake word: ignored unverified "$said" while speaking');
              return _heardNothing();
            }
          }
          if (wakeOnly) {
            debugPrint('wake word: "$said", the next utterance is for $assistantName');
            if (_micMuted) {
              _wake.reset();
            } else {
              _wakeCue();
            }
            return _heardNothing();
          }
          said = rest;
        } else if (busy && !wasBargeIn) {
          if (_telegramTurn && e.text.isNotEmpty) {
            // The user talks at the Mac while a Telegram answer is being written: they are back.
            if (_canDetachActiveTurn) {
              _detachActiveTurn();
            } else if (_isCompactingPastThreshold) {
              final level = decision.level;
              final speaker = _speakerTag(seen, level, probe: lastProbe);
              _pendingAfterCompaction = (
                text: e.text,
                telegram: false,
                notice: false,
                level: level,
                speaker: speaker,
              );
              _lastText = e.text;
              lastHeard = e.text;
              _earconTick();
              _updatePresence();
              notifyListeners();
              return;
            } else {
              _stopTurn();
            }
          } else if ((wasDeferred || wasDetachPending || _canDetachActiveTurn) &&
              WakeWord.hasWord(said) &&
              decision.verdict == GateVerdict.take) {
            if (_canDetachActiveTurn) {
              _carry = '';
              _detachActiveTurn();
            } else if (_isCompactingPastThreshold) {
              final level = decision.level;
              final speaker = _speakerTag(seen, level, probe: lastProbe);
              _pendingAfterCompaction = (
                text: said,
                telegram: false,
                notice: false,
                level: level,
                speaker: speaker,
              );
              _carry = '';
              _lastText = said;
              lastHeard = said;
              named ? _wakeCue() : _earconTick();
              _updatePresence();
              notifyListeners();
              return;
            } else {
              final fa = _firstAudioAt;
              final continuation = fa == null || speechStart.difference(fa) < continuationWindow;
              _carry = continuation ? _lastText : '';
              _stopTurn(bargeIn: speaking || _speechHold.holding);
            }
          } else if (wasDeferred && WakeWord.hasWord(said) && decision.verdict == GateVerdict.confirm && seen != null) {
            // Keep speaking until the owner confirms the unsure utterance.
          } else {
            debugPrint('ignored ${e.seconds.toStringAsFixed(1)}s of audio while speaking (no barge-in)');
            return _heardNothing();
          }
        }
        var text = said;
        var level = decision.level;
        var speaker = _speakerTag(seen, level, probe: lastProbe);
        if (text.isEmpty) {
          // A short word Parakeet could not make out. If it cut off the answer to what the user
          // had just said, that is asked again rather than lost; otherwise back to listening.
          debugPrint('heard nothing intelligible (${e.seconds.toStringAsFixed(1)}s)');
          if (!wasBargeIn || _carry.isEmpty) return _heardNothing();
          text = _carry;
          _carry = '';
          level = _lastLevel;
          speaker = _lastSpeaker ?? speaker;
        } else if (_carry.isNotEmpty) {
          text = '$_carry $text';
          _carry = '';
          // Two people's words in one turn: the least-trusted one's level.
          if (_lastLevel < level) {
            level = _lastLevel;
            speaker = _lastSpeaker ?? speaker;
          }
        }
        // While an order waits for the owner's confirmation, only what may be the owner's joins it.
        if (_held != null && ((seen?.identity.isOther ?? false) || decision.verdict == GateVerdict.ignore)) {
          debugPrint('voice: "$text" is not joined to the order waiting to be confirmed (${seen?.identity ?? 'too short'})');
          return _heardNothing();
        }
        if (_held == null && decision.verdict == GateVerdict.ignore) {
          // Too short to judge, with a voice around that may not talk to Minerva.
          debugPrint('voice: ignored "$text" (too short to judge, a level 0 voice is around)');
          return _heardNothing();
        }
        _lastText = text;
        lastHeard = text;
        debugPrint('heard: "$text" (${e.seconds.toStringAsFixed(1)}s, '
            'stt done ${e.sttDone.difference(e.speechEnd).inMilliseconds}ms after speech end)');
        named ? _wakeCue() : _earconTick();
        // A voice the profile is not sure of: the owner confirms first.
        if (_held != null || decision.verdict == GateVerdict.confirm) return _confirmFirst(text, e, seen);
        _turnSpeechEnd = e.speechEnd;
        _lastLevel = level;
        _lastSpeaker = speaker;
        _ask(text, level: level, speaker: speaker);
    }
  }

  void _onDisplayEvent(String event) {
    proactive?.recordUserActivity();
    final pv = _activeProjectView;
    if (pv != null) {
      final action = ProjectViews.matchButtonAction(pv, event);
      if (action != null) {
        if (action.launchesWorker) {
          final targetProject = action.workerProject ?? pv.project;
          final cwd = targetProject.isNotEmpty ? projects.resolve(targetProject) : null;
          if (action.dismiss != false) {
            projectViews.dismiss(pv.id);
          }
          unawaited(workers.start(
            action.workerTitle ?? action.label,
            action.workerTask!,
            cwd: cwd,
            origin: 'Project view #${pv.id}: ${pv.title}',
          ));
          unawaited(_toIdle());
          return;
        }
        if (action.dismissOnly) {
          dismissProjectView(pv.id);
          return;
        }
        if (action.sendsMessage) {
          if (action.dismiss == true) {
            projectViews.dismiss(pv.id);
          }
          final msg = '[display] [project: ${pv.project}] ${action.message!}';
          if (_isCompactingPastThreshold) {
            _pendingAfterCompaction = (text: msg, telegram: false, notice: false, level: 3, speaker: null);
            _carry = '';
            _turnSpeechEnd = null;
            return;
          }
          if (busy) {
            _canDetachActiveTurn ? _detachActiveTurn() : _stopTurn();
            _carry = '';
          }
          _turnSpeechEnd = null;
          _ask(msg);
          return;
        }
      }
    }
    final forwarded = pv != null && event.startsWith('[display] ')
        ? '[display] [project: ${pv.project}] ${event.substring('[display] '.length)}'
        : event;
    if (_isCompactingPastThreshold) {
      _pendingAfterCompaction = (text: forwarded, telegram: false, notice: false, level: 3, speaker: null);
      _carry = '';
      _turnSpeechEnd = null;
      return;
    }
    if (busy) {
      _canDetachActiveTurn ? _detachActiveTurn() : _stopTurn();
      _carry = '';
    }
    _turnSpeechEnd = null;
    _ask(forwarded);
  }

  /// A credential typed in a vault form (here or on the phone): its values go to the vault, and
  /// the brain only hears that it was saved.
  Future<void> _onVaultSubmission(VaultSubmission s) async {
    String event;
    try {
      await vault.save(s.name, s.description, [for (final (n, v, secret) in s.fields) VaultField(n, v, secret: secret)]);
      event = '[display] saved credential ${s.name} (fields ${s.fieldNames.join(', ')})';
    } catch (e) {
      // The error never contains a value; scrubbed anyway.
      event = vault.scrub('[display] could not save credential ${s.name}: $e');
    }
    _onDisplayEvent(event);
  }

  /// Speech that ended without a turn: the user is no longer talking, nothing is carried over,
  /// and whatever waited for the silence (notices, the status line) goes on.
  void _heardNothing() {
    _userSpeaking = false;
    _clearSpeechProbeState();
    _clearIncomingVoice();
    final delay = _activeRetryDelay = nextRetrySilence();
    _speechHold.userStopped(wait: (!_micMuted && wakeActive) ? speechSilence : delay);
    _scheduleResumeIfPaused(wait: delay);
    _barged = false;
    _carry = '';
    _updatePresence();
    _drainNotices();
    notifyListeners();
  }

  /// The user talked over the assistant: stop the voice and the brain at once.
  void _bargeIn() {
    _barged = true;
    final fa = _firstAudioAt;
    final continuation = fa == null || _clock().difference(fa) < continuationWindow;
    _carry = continuation ? _lastText : '';
    debugPrint('barge-in${continuation ? ' (continuation: merging with previous utterance)' : ''}');
    _stopTurn(bargeIn: true);
  }

  void _pauseSpeech() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
    if (_speechPaused) return;
    debugPrint('voice: mic muted, pausing playback while somebody is talking');
    _speechPaused = true;
    _speechTracker.onPaused();
    _pauseAudio();
    presence.reset();
  }

  void _scheduleResumeIfPaused({Duration? wait}) {
    if (!_speechPaused || _someoneSpeaking) return;
    _resumeTimer?.cancel();
    final delay = wait ?? (_activeRetryDelay = nextRetrySilence());
    _resumeTimer = Timer(delay, _resumeSpeech);
  }

  void _resumeSpeech() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
    if (!_speechPaused) return;
    if (_someoneSpeaking) {
      debugPrint('voice: somebody is still talking before resume, staying paused');
      return;
    }
    debugPrint('voice: silence, resuming paused playback (${_pausedAudio.length} queued chunk(s))');
    _speechPaused = false;
    _speechTracker.onResumed();
    _resumeAudio();
    if (_pausedAudio.isNotEmpty) {
      final queued = List<Speech>.of(_pausedAudio);
      _pausedAudio.clear();
      _firstAudioAt ??= DateTime.now();
      for (final s in queued) {
        _playSpeech(s.text, s.samples, fromPaused: true);
      }
    }
    _updatePresence();
    _drainNotices();
    notifyListeners();
  }

  void _clearPause() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
    _speechPaused = false;
    _pausedAudio.clear();
  }

  void _silenceAudioForDetach() {
    _generation++;
    _pendingTts = 0;
    _sentence.clear();
    _speechHold.clear();
    _clearPause();
    _stopAudio();
    display.cancelPartial();
    phone?.cancelPartial();
  }

  /// Detaches the active >30 s foreground conversation turn into a background worker without
  /// interrupting its running session or replaying any tool calls, and replaces the foreground
  /// brain with a forked session sharing the same conversation prefix.
  void _detachActiveTurn() {
    final oldSlot = _activeSlot;
    final turn = _activeTurn;
    if (oldSlot == null || turn == null || oldSlot.detached) return;

    _detachTimer?.cancel();
    _detachTimer = null;
    _brainSub?.cancel();
    _brainSub = null;
    oldSlot.detached = true;
    oldSlot.session.disableCrashRetry();

    final spokenPreamble = _reply.toString().trim();
    _reply.clear();
    if (spokenPreamble.isNotEmpty) {
      store.addMessage('assistant', '$spokenPreamble [continued in background]');
    }
    final unsentTg = _telegramTurn ? _telegramText.toString().trim() : '';
    if (unsentTg.isNotEmpty) {
      unawaited(telegram?.send(unsentTg));
    }
    _endTelegramTurn();

    _generation++;
    _pendingTts = 0;
    _sentence.clear();
    _speechHold.clear();
    _clearPause();
    _clearSpeechProbeState();
    _speechTracker.clearActive();
    _stopAudio();
    display.cancelPartial();
    phone?.cancelPartial();
    _setActivity('');

    _jobLocks?.release(type: JobLocks.typeBrainTurn, id: 'main');
    turn.noticeLock = _activeNoticeLock;
    _activeNoticeLock = null;

    final title = detachedTurnTitle(turn.userText);
    final origin = 'detached conversation turn (${turn.originChannel.name})';
    final wid = workers.adoptDetachedSession(
      title: title,
      task: turn.userText,
      provider: oldSlot.provider,
      sessionId: oldSlot.sessionId ?? oldSlot.session.currentSessionId,
      choice: oldSlot.choice,
      session: oldSlot.session,
      startedAt: turn.startedAt,
      progress: strings.activityThinking,
      initialStreamedText: spokenPreamble,
      origin: origin,
      allowComputerUse: !turn.thirdPartyTurn && turn.turnLevel >= 3,
      webhook: turn.thirdPartyTurn,
      turnLevel: turn.turnLevel,
      onComplete: (workerId, status, result) =>
          _onDetachedTurnFinished(oldSlot, workerId, title, turn, status, result),
    );
    oldSlot.workerId = wid;
    _runningDetachedIds.add(wid);
    _detachedTitles[wid] = title;
    _detachedSlots[wid] = oldSlot;

    final forkSource = oldSlot.sessionId ?? oldSlot.session.currentSessionId;
    final choice = activeBrainModel;
    final spare = _spareMcpPair;
    if (spare != null) {
      _spareMcpPair = null;
      _pendingFork = null;
      _installActiveSlot(_newBrain(mcpPair: spare, forkFromSessionId: forkSource, forChoice: choice), spare, choice: choice);
      unawaited(_ensureSpareMcpPair());
    } else {
      // Back-to-back detach before spare MCP server finished binding: bind as soon as it is ready.
      _pendingFork = (forkFromSessionId: forkSource, choice: choice, pairFuture: _ensureSpareMcpPair());
    }

    _rebuildDetachedNote();
    _activeTurn = null;
    _updatePresence();
    notifyListeners();
  }

  void _rebuildDetachedNote() {
    if (_runningDetachedIds.isEmpty) {
      _detachedNote = null;
      return;
    }
    final items = [
      for (final id in _runningDetachedIds)
        '#$id «${Untrusted.line(_detachedTitles[id] ?? 'Background turn', 80)}»',
    ].join(', ');
    final firstId = _runningDetachedIds.first;
    _detachedNote =
        '[detached turn → background worker $items] Your previous turn took over '
        '${turnDetachAfter.inSeconds} seconds and is STILL running in the background as worker $items '
        '(even if your forked transcript shows its in-flight tool call as interrupted). '
        'Do NOT repeat, retry or duplicate its work. You can check progress with worker_status $firstId '
        'or list_workers, steer it with message_worker $firstId, or stop it with stop_worker $firstId. '
        'Its final result will arrive automatically as a "[worker" message.';
  }

  void _onDetachedTurnFinished(
    _BrainSlot oldSlot,
    int workerId,
    String title,
    _TurnContext turn,
    String status,
    String result,
  ) {
    if (oldSlot.completionHandled) return;
    oldSlot.completionHandled = true;
    _runningDetachedIds.remove(workerId);
    _detachedTitles.remove(workerId);
    _detachedSlots.remove(workerId);
    final nl = turn.noticeLock;
    turn.noticeLock = null;
    if (nl != null) {
      _jobLocks?.release(type: nl.$1, id: nl.$2);
    }
    unawaited(oldSlot.mcpPair.stop());

    if (status == 'stopped' || _disposed) {
      if (!_disposed) {
        _drainNotices();
        notifyListeners();
      }
      return;
    }

    _jobLocks?.acquire(
      type: JobLocks.typeDetachedReport,
      id: '$workerId',
      meta: {'title': title, 'status': status, 'channel': turn.originChannel.name},
      startedAt: _clock().millisecondsSinceEpoch,
    );
    _notices.add((
      text: Workers.report(
        workerId,
        title,
        done: status == 'done',
        result: result,
        origin: 'detached conversation turn',
      ),
      lockType: JobLocks.typeDetachedReport,
      lockId: '$workerId',
      originChannel: turn.originChannel,
    ));
    _idleCompaction?.activity();
    _drainNotices();
    notifyListeners();
  }

  void _flushPendingAfterCompaction() {
    if (_disposed || (_activeSlot?.compacting ?? false)) return;
    final pending = _pendingAfterCompaction;
    if (pending != null) {
      _pendingAfterCompaction = null;
      if (_canDetachActiveTurn) {
        _detachActiveTurn();
      } else if (busy) {
        _stopTurn();
      }
      _ask(
        pending.text,
        telegram: pending.telegram,
        notice: pending.notice,
        level: pending.level,
        speaker: pending.speaker,
      );
      return;
    }
    _drainNotices();
  }

  static final _leadingTagRe = RegExp(r'^(?:\[(?:telegram|speaker:[^\]]*|display|page|worker[^\]]*|routine[^\]]*|webhook[^\]]*|unmuted|mcp)\]\s*)+');
  static final _leadingTgBatchRe = RegExp(r'^\[Telegram message \d+/\d+\]\s*');
  static final _leadingQuotedUntrustedRe = RegExp(
    r'^\[replying to [^\n]+\]\s*<<<quoted message ([0-9a-f]+)\n[\s\S]*?\n>>>quoted message \1\s*',
  );
  static final _leadingQuotedTrustedRe = RegExp(
    r'^\[replying to [^\n]+\]\n(?:(?:>[^\n]*|\[from message\])(?:\n|$))+\s*',
  );

  @visibleForTesting
  static String detachedTurnTitle(String raw) {
    var stripped = raw.replaceFirst(_leadingTagRe, '');
    while (true) {
      final next = stripped
          .replaceFirst(_leadingTgBatchRe, '')
          .replaceFirst(_leadingQuotedUntrustedRe, '')
          .replaceFirst(_leadingQuotedTrustedRe, '')
          .trimLeft();
      if (next == stripped) break;
      stripped = next;
    }
    var cleaned = stripped.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) {
      cleaned = raw.replaceFirst(_leadingTagRe, '').replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    if (cleaned.isEmpty) return 'Background turn';
    return cleaned.length <= 60 ? cleaned : '${cleaned.substring(0, 59)}…';
  }

  /// Resolves a replied-to Telegram message sent by Minerva: proactive proposal metadata first,
  /// then in-memory sent full text ([cachedFullText]), then matching assistant history in [store].
  @visibleForTesting
  static String? resolveTelegramReplyFromStore(
    Store store, {
    int? messageId,
    int? dateSeconds,
    String? chunkText,
    String? cachedFullText,
  }) {
    if (messageId != null) {
      final p = store.proactiveProposalByTelegramMessageId(messageId);
      if (p != null) {
        final proj = p.project.isEmpty ? '' : ' (${p.project})';
        return '[proactive proposal #${p.id}$proj, status: ${p.status}] ${p.title}\n${p.why}\nPrompt: ${p.prompt}';
      }
    }
    final cached = cachedFullText?.trim();
    if (cached != null && cached.isNotEmpty) return cached;
    final chunk = chunkText?.trim() ?? '';
    if (chunk.isEmpty) return null;
    final normChunk = chunk.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normChunk.isEmpty) return null;
    final aroundMs = (dateSeconds != null && dateSeconds > 0) ? dateSeconds * 1000 : null;
    for (final candidate in store.candidateAssistantMessages(aroundMs: aroundMs)) {
      if (candidate.length <= chunk.length) continue;
      for (final part in TelegramFormat.chunks(candidate)) {
        final plainPart = TelegramFormat.plainTextFromMarkdown(part).replaceAll(RegExp(r'\s+'), ' ').trim();
        final rawPart = part.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (plainPart == normChunk || rawPart == normChunk) return candidate;
      }
      if (normChunk.length >= 24) {
        final plainAll = TelegramFormat.plainTextFromMarkdown(candidate).replaceAll(RegExp(r'\s+'), ' ').trim();
        final rawAll = candidate.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (plainAll.contains(normChunk) || rawAll.contains(normChunk)) return candidate;
      }
    }
    return null;
  }

  String? _resolveTelegramReplyMessage({
    int? messageId,
    int? dateSeconds,
    String? chunkText,
    String? cachedFullText,
  }) =>
      resolveTelegramReplyFromStore(
        store,
        messageId: messageId,
        dateSeconds: dateSeconds,
        chunkText: chunkText,
        cachedFullText: cachedFullText,
      );

  void _stopTurn({bool bargeIn = false}) {
    _detachTimer?.cancel();
    _detachTimer = null;
    _pendingAfterCompaction = null;
    _activeTurn = null;
    _logReply(interrupted: true);
    if (bargeIn && !_telegramTurn) {
      final held = [
        for (final s in _speechHold.pending)
          if (s.generation == _generation) s.text,
      ];
      final captured = _speechTracker.captureInterruption(
        heldSentences: held,
        partialSentence: _sentence.toString(),
      );
      if (captured != null) {
        debugPrint('voice: interrupted (said: "${captured.said}", unsaid: "${captured.unsaid}")');
      }
    } else {
      _speechTracker.clearActive();
    }
    // What a Telegram turn already wrote goes out, marked as cut short: it was lost before, and
    // the answer is often all there is (the brain has no other place to put it).
    if (_telegramTurn) _sendTelegramText(interrupted: true);
    _endTelegramTurn();
    _generation++;
    _pendingTts = 0;
    _sentence.clear();
    _speechHold.clear();
    _clearPause();
    _clearSpeechProbeState();
    _stopAudio(bargeIn: bargeIn);
    if (ready) _brain.interrupt();
    display.cancelPartial();
    phone?.cancelPartial();
    _releaseTurnLocks();
    _setActivity('');
    _updatePresence();
  }

  void _releaseTurnLocks() {
    _jobLocks?.release(type: JobLocks.typeBrainTurn, id: 'main');
    final active = _activeNoticeLock;
    _activeNoticeLock = null;
    if (active != null) {
      _jobLocks?.release(type: active.$1, id: active.$2);
    }
  }

  /// Starts a turn. [telegram]: it is answered on Telegram; [notice]: a worker report, routine or
  /// webhook (not something the user did, so it does not change where they are). While the mic
  /// is muted it is answered on Telegram too, when the chat can be written to.
  ///
  /// [level]: what the turn may do (see `voice_levels.dart`; 3 but for voice turns and routines a
  /// speaker below level 3 created), [speaker]: who said it, for a voice turn ([_speakerTag]).
  void _ask(
    String text, {
    bool telegram = false,
    bool notice = false,
    int level = 3,
    String? speaker,
    String? telegramLockId,
    List<String> telegramLockIds = const [],
    (String, String)? noticeLock,
  }) {
    final testAsk = askForTest;
    if (testAsk != null) {
      testAsk(text);
      return;
    }
    final event = text.startsWith('[display]') || text.startsWith('[page]') || text.startsWith('[worker') ||
        text.startsWith('[routine') || text.startsWith('[webhook') || text.startsWith('[unmuted]') ||
        text.startsWith('[mcp]');
    // A webhook or an email starts this turn: until the next one, only some tools work.
    _thirdPartyTurn = text.startsWith('[webhook');
    _turnLevel = text.startsWith('[routine') ? math.min(level, Routines.levelOf(text)) : level;
    _elevating = null;
    final originChannel = telegram
        ? DetachedOriginChannel.telegram
        : (onPhone ? DetachedOriginChannel.phone : DetachedOriginChannel.voice);
    final turnCtx = _TurnContext(
      userText: text,
      startedAt: _clock(),
      turnLevel: _turnLevel,
      thirdPartyTurn: _thirdPartyTurn,
      originChannel: originChannel,
      notice: notice,
      noticeLock: noticeLock,
    );
    _activeTurn = turnCtx;
    _activeSlot?.turn = turnCtx;
    _detachTimer?.cancel();
    _detachTimer = Timer(turnDetachAfter, () {
      if (_disposed || _activeTurn != turnCtx) return;
      if (_telegramInbox.isNotEmpty) _drainNotices();
    });
    final tag = speaker == null ? '' : '[speaker: $speaker] ';
    store.addMessage(event ? 'event' : 'user', telegram && !notice ? '[telegram] $text' : '$tag$text');
    if (!event && !notice) proactive?.recordUserActivity();
    _idleCompaction?.activity();
    if (!notice) _lastOnTelegram = telegram;
    final p = phone;
    final where = Telegram.turnTag(
      telegram: telegram,
      muted: _muted,
      reachable: this.telegram?.reachable ?? false,
      phone: p != null && p.active ? ' [phone ${p.width.round()}x${p.height.round()}]' : '',
      mutedNote: _mutedNote,
    );
    final written = where.startsWith(' [telegram]');
    _generation++;
    _pendingTts = 0;
    _sentence.clear();
    _speechHold.clear();
    _clearPause();
    _clearSpeechProbeState();
    _speechTracker.clearActive();
    _firstAudioAt = null;
    _telegramTurn = written;
    _telegramText.clear();
    if (written) _startTyping();
    _setActivity(strings.activityThinking);
    // Back to the first choice whose provider is not out (the preferred one once its limit is over).
    final want = limits.pick(brainChain, unavailable: unavailableProviders);
    if (want != activeBrainModel && !_brain.busy) _runBrainOn(want);
    final interrupted = formatInterruptedPrefix(isUserTurn: !notice && !event);
    _lastSent = '[${formatStamp(_clock())}]$where $interrupted$tag$text';
    final prevNotice = _activeNoticeLock;
    _activeNoticeLock = noticeLock;
    if (prevNotice != null && prevNotice != noticeLock) {
      _jobLocks?.release(type: prevNotice.$1, id: prevNotice.$2);
    }
    _jobLocks?.acquire(
      type: JobLocks.typeBrainTurn,
      id: 'main',
      meta: {'text': text, 'telegram': written, 'notice': notice},
      startedAt: _clock().millisecondsSinceEpoch,
    );
    if (telegramLockId != null) {
      _jobLocks?.release(type: JobLocks.typeTelegramMessage, id: telegramLockId);
    }
    for (final id in telegramLockIds) {
      _jobLocks?.release(type: JobLocks.typeTelegramMessage, id: id);
    }
    _sendToBrain(_lastSent!);
    final bp = _pendingFork == null ? _brain.processPid : null;
    if (bp != null) {
      unawaited(_jobLocks?.attachChildPid(type: JobLocks.typeBrainTurn, id: 'main', childPid: bp));
    }
    _updatePresence();
    notifyListeners();
  }

  // ---------------------------------------------------------------- brain

  /// Sends [text] to the brain, after notes about provider switches or detached turns if due.
  void _sendToBrain(String text) {
    final notes = [
      ?_switchNote,
      ?_detachedNote,
    ];
    _switchNote = null;
    _detachedNote = null;
    final full = notes.isEmpty ? text : '${notes.join('\n')}\n$text';
    final hook = sendToBrainForTest;
    if (hook != null) {
      hook(full);
      return;
    }
    final pending = _pendingFork;
    if (pending == null) {
      unawaited(_brain.send(full));
      return;
    }
    _sendChain = _sendChain.then((_) async {
      if (_disposed) return;
      if (_pendingFork == pending) {
        final pair = await pending.pairFuture;
        if (_disposed || _pendingFork != pending) {
          return;
        }
        _pendingFork = null;
        if (identical(_spareMcpPair, pair)) _spareMcpPair = null;
        _installActiveSlot(
          _newBrain(mcpPair: pair, forkFromSessionId: pending.forkFromSessionId, forChoice: pending.choice),
          pair,
          choice: pending.choice,
        );
        if (_activeTurn != null) _activeSlot?.turn = _activeTurn;
        unawaited(_ensureSpareMcpPair());
        await _brain.start();
        final bp = _brain.processPid;
        if (bp != null) {
          unawaited(_jobLocks?.attachChildPid(type: JobLocks.typeBrainTurn, id: 'main', childPid: bp));
        }
      }
      if (!_disposed && !(_activeSlot?.detached ?? true)) {
        await _brain.send(full);
      }
    }).catchError((Object e) {
      debugPrint('brain forked send failed: $e');
    });
  }

  /// The brain's turn ended: its provider answered (any limit is over), or it is out (usage
  /// limit, signed out) and the message goes again to the next of [brainChain]. True when it did.
  bool _fallBack(TurnDone e) {
    final from = activeBrainModel;
    final limit = e.limit;
    if (e.interrupted) return false;
    if (limit == null) {
      if (e.error == null) limits.clear(from.provider);
      return false;
    }
    limits.hit(from.provider, limit);
    final to = limits.next(brainChain, from.provider, unavailable: unavailableProviders);
    final sent = _lastSent;
    debugPrint('brain: ${from.provider.name} is out ($limit)'
        '${to == null ? '' : ', going on with ${to.provider.name}'}');
    if (to == null || sent == null) return false;
    _logReply(interrupted: false);
    _runBrainOn(to);
    final notice = strings.providerFellBack(from.provider.label, to.provider.label);
    if (_telegramTurn) {
      unawaited(telegram?.send(notice));
    } else {
      _say(notice, lang: appLocale.languageCode);
    }
    _sendToBrain(sent);
    notifyListeners();
    return true;
  }

  static final _sentenceEnd = RegExp(r'[.!?…:;](\s|$)');

  void _onBrainForSlot(_BrainSlot slot, BrainEvent e) {
    if (slot.detached || !identical(slot, _activeSlot)) return;
    _onBrain(e);
  }

  void _onBrain(BrainEvent e) {
    switch (e) {
      case TextDelta():
        _reply.write(e.text);
        if (activity.isNotEmpty) _setActivity('');
        if (_telegramTurn) {
          _telegramText.write(e.text);
        } else {
          _sentence.write(e.text);
          _flushSentences(final_: false);
        }
      case ToolStart():
        if (_reply.isNotEmpty) _reply.write(' ');
        if (_telegramTurn) {
          // What it wrote before the tool ("let me check") goes out now.
          _sendTelegramText();
        } else {
          _flushSentences(final_: true);
        }
        final l = strings;
        _setActivity(switch (e.name) {
          'WebSearch' || 'web_search' => l.activityWebSearch,
          'WebFetch' || 'web_fetch' => l.activityWebFetch,
          'get_state' => l.activityLookingAtScreen,
          // Loading a deferred tool (design §3.1.4); use_tool's own activity comes with the call.
          'ToolSearch' || 'load_tools' || 'use_tool' => l.activityThinking,
          _ => l.activityPreparingDisplay,
        });
      case ToolInput():
        presence.bumpActivity(0.1);
        if (_isDisplayTool(e.name)) {
          if (onPhone) {
            phone!.partial(e.name, e.partialJson);
          } else {
            // A view on its way while the window is the orb: the full view comes back to show it
            // as it streams in.
            if (_usingMac && _showingTools.contains(e.name)) unawaited(_useMac(false));
            display.streamPartial(e.name, e.partialJson);
          }
        }
      case MessageTaken():
        break;
      case Described():
        _described(e);
      case FastModeState():
        if (fastUnavailable != (e.on ? null : e.reason)) {
          fastUnavailable = e.on ? null : e.reason;
          notifyListeners();
        }
      case Compacting():
        _activeSlot?.compacting = e.active;
        // Takes a few seconds once the context is full; say why the answer is late. Not for a
        // compaction between turns (see [IdleCompaction]): nobody is waiting for it.
        if (_brain.busy) _setActivity(e.active ? strings.activityCompacting : strings.activityThinking);
        if (!e.active) _flushPendingAfterCompaction();
      case Compacted():
        _activeSlot?.compacting = false;
        debugPrint(e.ok
            ? 'brain: conversation compacted${e.before == null ? '' : ' (${e.before} → ${e.after} tokens)'}'
            : 'brain: conversation not compacted: ${e.error}');
        _flushPendingAfterCompaction();
      case TurnDone():
        _activeSlot?.compacting = false;
        _detachTimer?.cancel();
        _detachTimer = null;
        _idleCompaction?.activity();
        if (_fallBack(e)) return;
        _activeTurn = null;
        _logReply(interrupted: e.interrupted);
        // An interrupted Telegram turn was ended by _stopTurn (a new turn may have started since).
        final toTelegram = _telegramTurn && !e.interrupted;
        if (e.interrupted) {
          display.cancelPartial();
          phone?.cancelPartial();
        } else if (toTelegram) {
          _sendTelegramText();
        } else {
          _flushSentences(final_: true);
        }
        _setActivity('');
        if (e.error != null) {
          debugPrint('turn error: ${e.error}');
          if (toTelegram) {
            unawaited(telegram?.send(strings.brainError));
          } else {
            _say(strings.brainError, lang: appLocale.languageCode);
          }
        }
        if (toTelegram) _endTelegramTurn();
        _releaseTurnLocks();
        _updatePresence();
        _drainNotices();
    }
  }

  void _logReply({required bool interrupted}) {
    final text = _reply.toString().trim();
    _reply.clear();
    if (text.isNotEmpty) store.addMessage('assistant', interrupted ? '$text [interrupted]' : text);
  }

  /// Hands a worker report or a routine prompt to the brain as soon as it is free (not
  /// talking, not thinking, the user not speaking). Its answer is spoken, or written on Telegram
  /// when the user is away from the Mac ([Telegram.answersNotice]).
  static final _routineNoticeRunRe = RegExp(r'^\[routine \d+ «[^\n]*», due [^\n]*, run (\d+)');

  void _onWebhook(Map<String, dynamic> ev) {
    final id = 'wh-${++_lockSeq}';
    _jobLocks?.acquire(
      type: JobLocks.typeWebhookNotice,
      id: id,
      meta: {
        'webhook': '${ev['webhook'] ?? '?'}',
        if (ev['method'] != null) 'method': '${ev['method']}',
        if (ev['path'] != null) 'path': '${ev['path']}',
        if (ev['file'] != null) 'file': '${ev['file']}',
      },
      startedAt: _clock().millisecondsSinceEpoch,
    );
    _notices.add((text: Webhooks.describe(ev), lockType: JobLocks.typeWebhookNotice, lockId: id, originChannel: null));
    _idleCompaction?.activity();
    _drainNotices();
  }

  void notify(String text) {
    final m = _routineNoticeRunRe.firstMatch(text);
    _notices.add((
      text: text,
      lockType: m == null ? null : JobLocks.typeRoutineRun,
      lockId: m?.group(1),
      originChannel: null,
    ));
    _idleCompaction?.activity();
    _drainNotices();
  }

  void _drainNotices() {
    if (!ready || _userSpeaking || _flushingMic > 0 || _held != null) return;
    if (busy) {
      // Only a user message on Telegram may detach a >30 s turn (never background notices).
      if (_telegramInbox.isNotEmpty && _canDetachActiveTurn && !speaking && !_speechHold.holding) {
        _detachActiveTurn();
      } else {
        return;
      }
    }
    if (_telegramInbox.isNotEmpty) {
      _turnSpeechEnd = null;
      if (_telegramInbox.length == 1) {
        final item = _telegramInbox.removeAt(0);
        _ask(item.text, telegram: true, telegramLockId: item.lockId);
      } else {
        final batch = List.of(_telegramInbox);
        _telegramInbox.clear();
        final combined = [
          for (var i = 0; i < batch.length; i++) '[Telegram message ${i + 1}/${batch.length}]\n${batch[i].text}',
        ].join('\n\n');
        final lockIds = [for (final item in batch) if (item.lockId != null) item.lockId!];
        _ask(combined, telegram: true, telegramLockIds: lockIds);
      }
      return;
    }
    if (!_muted && _unsaid.isNotEmpty) {
      // The sound is back: what Minerva could not say, told now in a few words.
      final held = _unsaid.join(' ');
      _unsaid.clear();
      _turnSpeechEnd = null;
      _ask('[unmuted] The Mac\'s sound is back and the user is listening again. While it was off you could not '
          'speak; this is what you would have said:\n$held\nTell them now, briefly: one short summary if '
          'there are several things, and skip what no longer matters.', notice: true);
      return;
    }
    if (_notices.isEmpty) return;
    _turnSpeechEnd = null;
    final item = _notices.removeAt(0);
    final t = telegram;
    final bool toTelegram;
    if (t == null || !t.reachable) {
      toTelegram = false;
    } else {
      toTelegram = switch (item.originChannel) {
        DetachedOriginChannel.telegram => true,
        DetachedOriginChannel.phone => !onPhone && !window.open,
        DetachedOriginChannel.voice => !window.open && !onPhone,
        null => Telegram.answersNotice(
            reachable: t.reachable,
            lastOnTelegram: _lastOnTelegram,
            windowOpen: window.open,
            onPhone: onPhone,
          ),
      };
    }
    _ask(
      item.text,
      telegram: toTelegram,
      notice: true,
      noticeLock: item.lockType != null && item.lockId != null ? (item.lockType!, item.lockId!) : null,
    );
  }

  // ---------------------------------------------------------------- telegram

  /// A message from the user on Telegram: answered there as soon as the brain is free.
  void _onTelegram(String text) {
    proactive?.recordUserActivity();
    final id = 'tg-${++_lockSeq}';
    _jobLocks?.acquire(
      type: JobLocks.typeTelegramMessage,
      id: id,
      meta: {'text': text},
      startedAt: _clock().millisecondsSinceEpoch,
    );
    _telegramInbox.add((text: text, lockId: id));
    unawaited(telegram?.typing());
    _drainNotices();
  }

  @override
  Future<void> openProjectView(int id, {bool pushToPhone = true}) async {
    if (!ready || _disposed) return;
    proactive?.recordUserActivity();
    final item = projectViews.byId(id);
    if (item == null) return;
    _activeProjectView = item;
    if (!onPhone) await _useMac(false);
    if (pushToPhone && onPhone) {
      // Send active_project_view first so the phone enables scrollable mode before layout.
      _pushState();
      await _onPhoneTool('show', item.view);
    } else {
      await DisplayRunner.run(display, 'show', item.view);
      _displayLog.record('show', item.view);
    }
    _pushState();
    notifyListeners();
  }

  @override
  void dismissProjectView(int id) {
    if (!ready || _disposed) return;
    proactive?.recordUserActivity();
    projectViews.dismiss(id);
    if (_activeProjectView?.id == id) {
      goHome();
    }
  }

  @override
  void dismissActiveProjectView() {
    final id = _activeProjectView?.id;
    if (id == null) {
      goHome();
      return;
    }
    dismissProjectView(id);
  }

  @override
  Future<void> launchProactiveProposal(int id) async {
    if (!ready || _disposed) return;
    final p = proactive;
    if (p != null) {
      await p.launchProposal(id, origin: 'Minerva UI proactive proposal #$id');
      return;
    }
    final proposal = store.proactiveProposalById(id);
    if (proposal == null || !store.claimProactiveProposal(id)) return;
    String? cwd;
    if (proposal.project.isNotEmpty) {
      cwd = projects.resolve(proposal.project);
      if (cwd == null) {
        store.revertProactiveProposalPending(id);
        return;
      }
    }
    try {
      final wid = await workers.start(
        proposal.title,
        proposal.prompt,
        cwd: cwd,
        origin: 'Minerva UI proactive proposal #$id',
      );
      store.markProactiveProposalLaunched(id, workerId: wid, launchedAt: _clock().millisecondsSinceEpoch);
    } catch (e) {
      debugPrint('proactive: failed to launch worker for proposal $id: $e');
      store.revertProactiveProposalPending(id);
    }
  }

  @override
  void dismissProactiveProposal(int id) {
    if (!ready || _disposed) return;
    final p = proactive;
    if (p != null) {
      p.dismissProposal(id);
    } else {
      store.dismissProactiveProposal(id);
    }
  }

  void _syncProactiveGenerating() {
    if (_disposed) return;
    final next = proactive?.isGenerating ?? false;
    final nextProject = next ? proactive?.activeGeneratingProject : null;
    if (_generatingProactive.value == next && _generatingProactiveProject.value == nextProject) return;
    _generatingProactiveProject.value = nextProject;
    _generatingProactive.value = next;
    _pushState();
  }

  @override
  Future<void> triggerProactiveNow({String? project}) async {
    if (!ready || _disposed) return;
    final p = proactive;
    if (p == null) return;
    await p.triggerNow(project: project);
  }

  /// Runs an isolated, toolless one-shot brain turn to generate up to 4 proactive task proposals
  /// without polluting the user's main conversation history.
  Future<String?> _generateProactiveSuggestions(String systemPrompt, String userPrompt) async {
    final chain = brainChain;
    final tried = <BrainProvider>{};
    var choice = limits.pick(chain, unavailable: unavailableProviders);
    while (true) {
      tried.add(choice.provider);
      final r = choice.resolve(_catalogs[choice.provider]);
      final mcp = DisplayMcpServer(
        tools: const [],
        handler: (_, _) async => const ToolResult.error('error: no tools available'),
      );
      BrainSession? session;
      StreamSubscription<BrainEvent>? sub;
      try {
        await mcp.start();
        session = BrainSession.create(
          provider: choice.provider,
          model: r.model,
          effort: r.effort,
          fast: r.fast,
          systemPrompt: systemPrompt,
          mcpUrl: mcp.url,
          workDir: '${store.dir}/proactive',
          sessionId: null,
          fileTools: false,
          toolSearch: false,
          omlxConfig: choice.provider == BrainProvider.omlx ? _omlxConfig() : null,
        );
        final text = StringBuffer();
        final done = Completer<TurnDone>();
        sub = session.events.listen((e) {
          if (e is TextDelta) text.write(e.text);
          if (e is TurnDone && !done.isCompleted) done.complete(e);
        });
        await session.start();
        await session.send(userPrompt);
        final res = await done.future.timeout(const Duration(minutes: 2));
        if (res.limit != null) {
          limits.hit(choice.provider, res.limit!);
          final next = limits.next(chain, choice.provider, unavailable: {...unavailableProviders, ...tried});
          if (next != null) {
            choice = next;
            continue;
          }
          return null;
        }
        if (res.error != null) {
          debugPrint('proactive: brain error (${choice.provider.name}): ${res.error}');
          return null;
        }
        final out = res.result.trim().isNotEmpty ? res.result.trim() : text.toString().trim();
        return out.isEmpty ? null : out;
      } catch (e) {
        debugPrint('proactive: generator error (${choice.provider.name}): $e');
        return null;
      } finally {
        await sub?.cancel();
        session?.dispose();
        await mcp.stop();
      }
    }
  }

  /// Sends what the brain wrote since the last send.
  /// Sends what the brain wrote since the last tool; [interrupted]: the turn was cut short, and
  /// the chat is told so.
  void _sendTelegramText({bool interrupted = false}) {
    final text = _telegramText.toString().trim();
    _telegramText.clear();
    if (text.isEmpty) return;
    unawaited(telegram?.send(interrupted ? '$text\n\n${strings.telegramInterrupted}' : text));
  }

  /// "typing…" in the chat while the brain works (it lasts about five seconds each time).
  void _startTyping() {
    _typingTimer?.cancel();
    unawaited(telegram?.typing());
    _typingTimer = Timer.periodic(const Duration(seconds: 4), (_) => unawaited(telegram?.typing()));
  }

  void _endTelegramTurn() {
    _telegramTurn = false;
    _telegramText.clear();
    _typingTimer?.cancel();
    _typingTimer = null;
  }

  bool _isDisplayTool(String name) => DisplayController.toolSpecs.any((t) => t.name == name);

  void _flushSentences({required bool final_}) {
    var text = _sentence.toString();
    while (true) {
      final m = _sentenceEnd.firstMatch(text);
      if (m == null) break;
      _say(text.substring(0, m.end));
      text = text.substring(m.end);
    }
    _sentence.clear();
    if (final_) {
      _say(text);
    } else {
      _sentence.write(text);
    }
  }

  /// Speaks [text] in the brain's language, or [lang] (for the app's own lines); while Minerva is
  /// muted it is held for when the sound comes back. Muted turns are written on Telegram instead
  /// when it can be ([_ask]): only those without a chat get here. With the wake word mode on,
  /// she does not start talking while somebody else is: it waits for them ([SpeechHold]).
  void _say(String text, {String? lang}) {
    if (Speaker.cleanForSpeech(text).isEmpty) return;
    if (_muted) return _hold(text);
    final mutedWait = _mutedSilenceRemaining;
    if (_speechHold.holding ||
        SpeechHold.waits(
          wakeActive: wakeActive,
          micMuted: _micMuted,
          userSpeaking: _someoneSpeaking && !_ignoredSpeechActive,
          recentlySpoke: mutedWait != null,
          speaking: speaking,
          telegram: _telegramTurn,
        )) {
      final wasHolding = _speechHold.holding;
      if (!wasHolding) debugPrint('voice: somebody is talking, the reply waits for silence');
      _speechHold.add(_generation, text, lang: lang, capped: !_micMuted);
      if (!wasHolding && !_someoneSpeaking && mutedWait != null) {
        _speechHold.userStopped(wait: mutedWait);
      }
      return _updatePresence();
    }
    _speak(text, lang: lang);
  }

  void _speak(String text, {String? lang}) {
    _pendingTts++;
    _speechTracker.onQueuedForTts(text);
    final hook = speakForTest;
    if (hook != null) {
      hook(_generation, text, lang);
    } else {
      _speaker.say(_generation, text, lang: lang);
    }
    _updatePresence();
  }

  void _hold(String text) {
    text = text.trim();
    if (text.isNotEmpty) _unsaid.add(text);
  }

  /// What waited for silence ([_speechHold]): spoken now, but what a stopped turn left. Held
  /// in its turn instead if the sound went off meanwhile.
  void _sayHeld(List<HeldSentence> sentences) {
    final current = sentences.where((s) => s.generation == _generation).toList();
    if (_micMuted && _someoneSpeaking) {
      // Uncapped polite mode: someone started talking right as the backoff timer fired — re-hold.
      for (final s in current) {
        _speechHold.add(s.generation, s.text, lang: s.lang, capped: false);
      }
      _updatePresence();
      return;
    }
    debugPrint('voice: ${_someoneSpeaking ? 'still talking after ${_speechHold.cap.inSeconds}s' : 'silence'}, '
        'speaking ${current.length} held sentence(s)');
    for (final s in current) {
      _muted ? _hold(s.text) : _speak(s.text, lang: s.lang);
    }
    _updatePresence();
    _drainNotices();
    notifyListeners();
  }

  // ---------------------------------------------------------------- tools

  Future<ToolResult> _handleToolForSlot(_BrainSlot slot, String name, Map<String, dynamic> args) async {
    final isDetached = slot.detached;
    // A message to a computer-use worker is more computer use: the same limits.
    final guarded = guardedAs(name, args, isComputer: workers.isComputer);
    final thirdParty = isDetached ? (slot.turn?.thirdPartyTurn ?? false) : _thirdPartyTurn;
    if (thirdParty && !Untrusted.webhookTools.contains(guarded) && !_displayTools.contains(guarded)) {
      debugPrint('tool $name withheld: the turn was started by a webhook');
      return ToolResult.error(Untrusted.withheld(guarded));
    }
    var level = isDetached ? (slot.turn?.turnLevel ?? 3) : _turnLevel;
    var elevated = false;
    if (!_levels.allows(level, guarded)) {
      if (isDetached) {
        return ToolResult.error(
          'error: $guarded needs a higher level than the speaker\'s (level $level) and cannot ask for '
          'biometric confirmation from a background turn.',
        );
      }
      final error = await _elevate(guarded);
      if (error != null) return ToolResult.error(error);
      elevated = true;
      level = _turnLevel;
      slot.turn?.turnLevel = 3;
    }
    // A routine remembers the level of who created it, and runs at it.
    if (Routines.levelTools.contains(name)) args = {...args, Routines.levelKey: level};
    // A worker started or resumed from a webhook or below level 3 cannot use computer_use,
    // and a worker started from a webhook turn keeps full webhook security restrictions.
    if (Workers.computerGuardTools.contains(name)) {
      args = {
        ...args,
        Workers.allowComputerKey: workerAllowsComputer(thirdPartyTurn: thirdParty, turnLevel: level),
        Workers.webhookKey: thirdParty,
      };
    }
    final r = await _runToolForSlot(slot, name, args);
    if (!elevated) return r;
    return ToolResult('[the owner confirmed with their fingerprint: this turn is level 3 now]\n${r.text}',
        png: r.png, jpeg: r.jpeg, isError: r.isError);
  }

  /// The tool whose limits (webhook turns, voice levels) a call of [name] gets: computer_use for
  /// message_worker to a computer-use worker ([isComputer]), else [name] itself.
  @visibleForTesting
  static String guardedAs(String name, Map<String, dynamic> args, {required bool Function(int id) isComputer}) {
    // Only message_worker's id is a worker's number; other tools' ids are text (a form's "vault-github").
    if (name != 'message_worker') return name;
    final id = args['id'];
    return id is num && isComputer(id.toInt()) ? 'computer_use' : name;
  }

  /// Whether a worker started or resumed in this turn may delegate to `computer_use`.
  @visibleForTesting
  static bool workerAllowsComputer({required bool thirdPartyTurn, required int turnLevel}) =>
      !thirdPartyTurn && turnLevel >= 3;

  /// [name] is beyond what the turn's speaker may do: the owner confirms with their fingerprint
  /// (or the PIN) that they want it, and the rest of the turn is level 3. Null when they did, else
  /// the error the brain gets. One question per turn: its other tools wait for the same answer.
  Future<String?> _elevate(String name) async {
    final level = _turnLevel;
    final gen = _generation;
    if (_elevatingFor != gen || _elevating == null) {
      _elevatingFor = gen;
      _elevating = _askElevation(name, level);
    }
    final ok = await _elevating!;
    if (gen != _generation) return 'error: the turn was interrupted';
    if (!ok) {
      return 'error: $name needs a higher level than the speaker\'s (level $level) and the owner did not '
          'confirm it with their fingerprint. Tell them you can\'t do that for them.';
    }
    _turnLevel = 3;
    return null;
  }

  Future<bool> _askElevation(String name, int level) async {
    // Another confirmation is on screen (an order waiting for it): not two at once.
    if (_held != null || _pinEntry != null) return false;
    debugPrint('voice: $name is beyond level $level, asking for the owner\'s fingerprint');
    _setActivity(strings.confirmIdentityActivity);
    final r = await _checkOwner().timeout(confirmTimeout, onTimeout: () {
      _abandonCheck();
      return AuthResult.cancel;
    });
    if (activity == strings.confirmIdentityActivity) _setActivity('');
    debugPrint('voice: the owner\'s fingerprint for $name: ${r.name}');
    return r == AuthResult.ok;
  }

  Future<ToolResult> _runToolForSlot(_BrainSlot slot, String name, Map<String, dynamic> args) async {
    final isDetached = slot.detached;
    for (final p in providers) {
      if (p.handles(name)) {
        if (isDetached) {
          final wid = slot.workerId;
          if (wid != null) workers.setDetachedProgress(wid, _activityFor(name, strings));
          return p.call(name, args);
        }
        _setActivity(_activityFor(name, strings));
        final r = await p.call(name, args);
        // Computer use keeps the screen as it is: its agent works on it now.
        if (name == 'start_worker' && !r.isError) await _toIdle();
        return r;
      }
    }
    if (name == 'show' && args['project'] is String && (args['project'] as String).trim().isNotEmpty) {
      if (!isDetached) {
        display.cancelPartial();
        if (onPhone) phone?.cancelPartial();
      }
      final saved = projectViews.addFromShowArgs(args);
      if (saved.error != null) return ToolResult.error(saved.error!);
      return ToolResult('ok: saved pending view #${saved.id} on project ${saved.project}');
    }
    if (isDetached &&
        (name == VaultTools.requestTool.name ||
            name == _windowTool.name ||
            name == _snapshotTool.name ||
            _displayTools.contains(name))) {
      return ToolResult(
        'ok: this turn is running in the background while the user talks in the foreground, '
        'so "$name" was skipped. Include any findings, details or requests in your final report '
        'so the foreground assistant can present them.',
      );
    }
    if (name == VaultTools.requestTool.name) return _requestCredential(args);
    if (name == _languageTool.name) {
      final code = args['language'] as String?;
      if (code != 'system' && validLanguage(code) == null) {
        return ToolResult.error('error: language must be one of system, ${languageChoices.join(', ')}');
      }
      return ToolResult('ok. ${await setLanguage(code == 'system' ? null : code, tell: false)}');
    }
    if (name == _windowTool.name) {
      final orb = args['mode'] == 'orb';
      if (onPhone) return const ToolResult('ok: the phone is connected, the Mac window stays the orb.');
      if (!window.open) return const ToolResult('ok: the window is closed (the user is not at the Mac).');
      await _useMac(orb);
      return ToolResult(orb ? 'ok: the window is the orb.' : 'ok: the window is back.');
    }
    if (_showingTools.contains(name)) {
      if (_activeProjectView != null) {
        _activeProjectView = null;
        _pushState();
      }
      await _useMac(false);
    }
    if (onPhone) {
      final r = await _onPhoneTool(name, args);
      if (r != null) return r;
      // The phone left or did not answer: the call runs here (it is replayed if it comes back).
    }
    if (name == _snapshotTool.name) return _snapshot();
    final text = await DisplayRunner.run(display, name, args);
    if (text.startsWith('error:')) return ToolResult.error(text);
    _displayLog.record(name, args);
    return ToolResult(text);
  }

  /// The work went to a worker: Minerva goes back to its idle screen. The view on screen is
  /// cleared, here and on the phone, and the full view comes back, as with minerva_window full.
  Future<void> _toIdle() async {
    final hadPv = _activeProjectView != null;
    _activeProjectView = null;
    if (onPhone) await _onPhoneTool('clear', const {});
    display.callTool('clear', const {});
    _displayLog.record('clear', const {});
    if (hadPv) _pushState();
    if (onPhone || !window.open) return notifyListeners();
    await _useMac(false);
    if (window.overlay) await window.setOverlay(false);
    notifyListeners();
  }

  /// vault_request: a form whose submission goes to the vault ([_onVaultSubmission]).
  Future<ToolResult> _requestCredential(Map<String, dynamic> args) async {
    if (vault.loadError != null) return ToolResult.error('error: ${vault.loadError}');
    final form = VaultTools.requestForm(args);
    if (form is String) return ToolResult.error(form);
    final r = await _handleToolForSlot(_activeSlot!, 'form', form as Map<String, dynamic>);
    if (r.isError) return r;
    final name = form['vault'];
    final fields = [for (final f in form['fields'] as List) (f as Map)['name']].join(', ');
    return ToolResult('ok: asking the user for credential $name on the display (fields $fields). You will '
        'get "[display] saved credential $name" or "[display] credential request $name cancelled"; you '
        'never see the values. Use {{vault:$name.<field>}} once it is saved.');
  }

  /// Shrinks the window to the orb while Minerva works in other apps of the Mac (the
  /// Mac keeps listening and speaking), or brings it back. Nothing changes while a phone is
  /// connected (the window is already the orb) or while the window is closed.
  Future<void> _useMac(bool on) async {
    if (on == _usingMac) return;
    if (on && (onPhone || !window.open)) return;
    _usingMac = on;
    debugPrint('window: ${on ? 'orb while using the Mac' : 'back from using the Mac'}');
    if (onPhone) return;
    await window.setOverlay(on, reason: 'computer');
    // Let the window settle (and the app behind it take the keyboard) before acting.
    await Future<void>.delayed(const Duration(milliseconds: 350));
  }

  /// The window became the orb because the user went to another app, or came back from it: while
  /// it is, a view Minerva shows brings the full view back, as when Minerva works in other apps.
  void _syncAway() {
    final away = !onPhone && window.overlay && window.reason == 'away';
    if (away == _away) return;
    _away = away;
    if (away && !_usingMac) {
      _usingMac = true;
      debugPrint('window: orb while the user is in another app');
    } else if (!away && !window.overlay) {
      _usingMac = false;
    }
    notifyListeners();
  }

  /// Runs a display tool (or snapshot) on the phone; null when it did not answer.
  Future<ToolResult?> _onPhoneTool(String name, Map<String, dynamic> args) async {
    final m = await phone!.call(name, args);
    if (m == null) return null;
    final text = '${m['text'] ?? ''}';
    if (m['error'] == true) return ToolResult.error(text);
    final png = m['png'];
    if (name != _snapshotTool.name) _displayLog.record(name, args);
    return ToolResult(text, png: png is String ? base64Decode(png) : null);
  }

  Future<ToolResult> _snapshot() async {
    final shot = await DisplayRunner.capture(screenKey);
    if (shot == null) return const ToolResult.error('error: display not ready');
    final (png, size) = shot;
    return ToolResult('Minerva display, ${size.width.round()}×${size.height.round()} logical px', png: png);
  }

  static String _activityFor(String tool, AppLocalizations l) => switch (tool) {
        'remember' || 'search_memories' || 'forget_memory' => l.activityRemembering,
        'search_history' => l.activitySearchingHistory,
        'read_skill' || 'save_skill' || 'delete_skill' => l.activityReadingSkill,
        'computer_use' => l.activityUsingComputer,
        'phone_call' => l.activityCalling,
        'contact' => l.activityContacts,
        'start_worker' || 'message_worker' => l.activityStartingWorker,
        'list_workers' || 'worker_status' || 'stop_worker' => l.activityCheckingWorkers,
        'routine' || 'list_routines' => l.activityScheduling,
        'webhook' || 'webhook_list' => l.activityWebhooks,
        'telegram_send_file' => l.activitySendingFile,
        'camera' => l.activityTakingPhoto,
        'run_command' => l.activityRunningCommand,
        'read_file' || 'list_dir' => l.activityReadingFiles,
        'write_file' => l.activityWritingFile,
        _ => l.activityUsingComputer,
      };

  // ---------------------------------------------------------------- output

  void _onSpeech(Speech s) {
    if (s.generation != _generation) return; // interrupted turn
    _pendingTts = math.max(0, _pendingTts - 1);
    if (_speechPaused) {
      _pausedAudio.add(s);
      _speechTracker.onPausedChunk(s.text);
      _updatePresence();
      return;
    }
    final mutedWait = _mutedSilenceRemaining;
    if (!_playing && !_telegramTurn && !_ignoredSpeechActive && (_someoneSpeaking || mutedWait != null)) {
      // Pre-check before starting TTS playback: somebody is already speaking (VAD or live mic
      // voice) or just finished within the backoff window. Hold playback instead of starting for
      // an instant and immediately cutting off.
      debugPrint('voice: pre-check detected incoming speech before TTS playback; waiting for silence');
      _speechPaused = true;
      _speechTracker.onPaused();
      _pausedAudio.add(s);
      _speechTracker.onPausedChunk(s.text);
      if (!_someoneSpeaking) {
        _scheduleResumeIfPaused(wait: mutedWait);
      }
      _updatePresence();
      notifyListeners();
      return;
    }
    if (_firstAudioAt == null) {
      _firstAudioAt = DateTime.now();
      final end = _turnSpeechEnd;
      if (end != null) debugPrint('first voice ${_firstAudioAt!.difference(end).inMilliseconds}ms after speech end');
    }
    _playSpeech(s.text, s.samples);
    _updatePresence();
  }

  int get _speechSampleRate => ready && _listenerReady ? _speaker.sampleRate : audio.playRate;

  Duration _audioDuration(Float32List samples) {
    final rate = _speechSampleRate;
    if (rate <= 0 || samples.isEmpty) return Duration.zero;
    return Duration(microseconds: (samples.length * Duration.microsecondsPerSecond) ~/ rate);
  }

  void _playSpeech(String text, Float32List samples, {bool fromPaused = false}) {
    _speechTracker.onPlayed(text, _audioDuration(samples), fromPaused: fromPaused);
    _play(samples);
  }

  void _play(Float32List samples) {
    if (onPhone) {
      phone!.sendVoice(samples);
    } else {
      unawaited(audio.play(samples));
    }
  }

  void _pauseAudio() {
    if (onPhone) {
      phone!.pauseVoice();
    } else {
      unawaited(audio.pause());
    }
  }

  void _resumeAudio() {
    if (onPhone) {
      phone!.resumeVoice();
    } else {
      unawaited(audio.resume());
    }
  }

  void _stopAudio({bool bargeIn = false}) {
    phone?.stopVoice(bargeIn: bargeIn);
    unawaited(audio.stop());
  }

  void _earconTick() {
    final e = _earcon;
    if (e != null && !_playing) _play(e);
  }

  /// "Minerva" was heard: the orb flashes (here and on the phone, through [_pushState]) and a
  /// short soft beep sounds. It plays once the utterance ended (and its audio is cut): it can't be
  /// in what is transcribed, and the echo canceller keeps it out of what comes next.
  void _wakeCue() {
    presence.cue();
    if (!ready || !_listenerReady) return;
    final b = _beep ??= _makeBeep(_speaker.sampleRate);
    if (!_playing) _play(b);
  }

  Float32List? _beep;

  /// A discreet 110 ms two-note beep (a fifth up), quieter than the voice.
  static Float32List _makeBeep(int rate) {
    final n = (rate * 0.11).round();
    final half = n ~/ 2;
    final out = Float32List(n);
    for (var i = 0; i < n; i++) {
      final first = i < half;
      final k = first ? i : i - half;
      final len = first ? half : n - half;
      final env = math.sin(math.pi * k / len);
      final f = first ? 880.0 : 1320.0;
      out[i] = 0.07 * env * env * math.sin(2 * math.pi * f * i / rate);
    }
    return out;
  }

  /// A soft 40 ms tick that says "heard you".
  static Float32List _makeEarcon(int rate) {
    final n = (rate * 0.04).round();
    final out = Float32List(n);
    for (var i = 0; i < n; i++) {
      final t = i / rate;
      final env = math.sin(math.pi * i / n);
      out[i] = 0.08 * env * env * math.sin(2 * math.pi * 1320 * t);
    }
    return out;
  }

  // ---------------------------------------------------------------- state

  void _setActivity(String text) {
    if (activity == text) return;
    activity = text;
    notifyListeners();
  }

  @visibleForTesting
  static PresenceMode presenceModeFor({
    required bool playing,
    required bool pendingTts,
    required bool firstAudioReady,
    required bool brainBusy,
    required bool muted,
    required bool micMuted,
  }) =>
      playing || (pendingTts && firstAudioReady)
          ? PresenceMode.speaking
          : brainBusy || pendingTts
              ? PresenceMode.thinking
              : muted || micMuted
                  ? PresenceMode.idle
                  : PresenceMode.listening;

  void _updatePresence() {
    if (!ready) return;
    final mode = presenceModeFor(
      playing: _playing && !_speechPaused,
      pendingTts: _pendingTts > 0 && !_speechPaused,
      firstAudioReady: _firstAudioAt != null,
      brainBusy: _brain.busy || _speechHold.holding || _speechPaused,
      muted: _muted,
      micMuted: _micMuted,
    );
    if (presence.mode != mode) presence.mode = mode;
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _subs) {
      s.cancel();
    }
    _noticeTimer?.cancel();
    _detachTimer?.cancel();
    _idleCompaction?.dispose();
    _foreignTimer?.cancel();
    _projectsSoon?.cancel();
    _projectsTick?.cancel();
    _speechHold.clear();
    _clearPause();
    _speechTracker.clearActive();
    _speechTracker.clearPending();
    _clearIncomingVoice();
    _logRotation?.cancel();
    _endPinEntry(null);
    _typingTimer?.cancel();
    proactive?.generating.removeListener(_syncProactiveGenerating);
    proactive?.dispose();
    _pendingProposals.dispose();
    _generatingProactive.dispose();
    _generatingProactiveProject.dispose();
    telegram?.dispose();
    window.removeListener(_syncAudio);
    window.removeListener(_syncAway);
    window.removeListener(_syncOutput);
    window.dispose();
    presence.removeListener(_pushState);
    unawaited(phone?.close());
    unawaited(closePairing());
    webhooks?.dispose();
    if (ready) {
      vault.removeListener(_onOmlxVaultChange);
      usage.dispose();
      todos.dispose();
      projectViews.dispose();
      routines.dispose();
      workers.dispose();
      _brainSub?.cancel();
      _brain.dispose();
      if (_listenerReady) {
        _listenerReady = false;
        _listener.dispose();
        _speaker.dispose();
      }
      final activePair = _activeSlot?.mcpPair;
      if (activePair != null) unawaited(activePair.stop());
      final sparePair = _spareMcpPair;
      _spareMcpPair = null;
      if (sparePair != null) unawaited(sparePair.stop());
      for (final ds in _detachedSlots.values) {
        unawaited(ds.mcpPair.stop());
      }
      _detachedSlots.clear();
      unawaited(externalMcp.closeAll());
      // Keep active SQLite job_locks rows so the next boot detects interrupted jobs.
      _jobLocks?.dispose();
      store.close();
    } else {
      _jobLocks?.dispose();
    }
    presence.dispose();
    display.dispose();
    super.dispose();
  }
}

/// What was said and waits for the owner to confirm it is theirs: its texts, and the voices to
/// learn from and the sightings to count as the owner's once they do.
enum DetachedOriginChannel { voice, phone, telegram }

typedef _PendingFork = ({
  String? forkFromSessionId,
  ModelChoice choice,
  Future<_BrainMcpPair> pairFuture,
});

typedef _PendingUserTurn = ({
  String text,
  bool telegram,
  bool notice,
  int level,
  String? speaker,
});

class _TurnContext {
  _TurnContext({
    required this.userText,
    required this.startedAt,
    required this.turnLevel,
    required this.thirdPartyTurn,
    required this.originChannel,
    required this.notice,
    this.noticeLock,
  });

  final String userText;
  final DateTime startedAt;
  int turnLevel;
  final bool thirdPartyTurn;
  final DetachedOriginChannel originChannel;
  final bool notice;
  (String, String)? noticeLock;
}

class _BrainSlotHolder {
  _BrainSlot? slot;
}

class _BrainMcpPair {
  _BrainMcpPair({required this.mcp, required this.mcpLoader, required this.holder});

  final DisplayMcpServer mcp;
  final DisplayMcpServer mcpLoader;
  final _BrainSlotHolder holder;
  bool _stopped = false;

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await Future.wait([mcp.stop(), mcpLoader.stop()]);
  }
}

class _BrainSlot {
  _BrainSlot({
    required this.provider,
    required this.choice,
    required this.mcpPair,
    this.sessionId,
  });

  late BrainSession session;
  final BrainProvider provider;
  ModelChoice choice;
  String? sessionId;
  final _BrainMcpPair mcpPair;
  bool detached = false;
  bool compacting = false;
  bool completionHandled = false;
  int? workerId;
  _TurnContext? turn;
}

class _Held {
  final texts = <String>[];
  final voices = <(Float32List, double, VoiceChannel)>[];
  final sightings = <VoiceSighting>[];
}
