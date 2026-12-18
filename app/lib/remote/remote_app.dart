import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';

import '../app/main_view.dart';
import '../app/proactive_proposals_panel.dart';
import '../app/settings.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../usage/usage_rings.dart';
import 'assist_overlay_bridge.dart';
import 'assist_overlay_screen.dart';
import 'audio_floor.dart';
import 'listening_notification.dart';
import 'pairing.dart';
import 'phone_control.dart';
import 'phone_control_page.dart';
import 'phone_hosts.dart';
import 'protocol.dart';
import 'remote_assistant.dart';
import 'remote_multi_view.dart';
import 'remote_projects.dart';
import 'remote_settings.dart';

/// Minerva on a phone: the remote of one or more desktop Minervas that do all the processing.
/// Its screens are in the primary desktop's language setting, else the phone's.
class RemoteApp extends StatelessWidget {
  const RemoteApp({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([languageSetting, assistantNameSetting]),
        builder: (context, _) {
          final language = languageSetting.value;
          return MaterialApp(
            title: assistantNameSetting.value,
            debugShowCheckedModeBanner: false,
            color: Colors.transparent,
            theme: minervaTheme(background: Colors.black),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: language == null ? null : Locale(language),
            localeListResolutionCallback: (locales, _) => resolveLocale(locales),
            home: const RemoteHome(),
          );
        },
      );
}

class RemoteHome extends StatefulWidget {
  const RemoteHome({super.key});

  @override
  State<RemoteHome> createState() => _RemoteHomeState();
}

class _RemoteHomeState extends State<RemoteHome> with WidgetsBindingObserver {
  /// Pairing links opened from outside the app (minerva://pair?...), see MainActivity.
  static const _links = MethodChannel('minerva/link');

  /// Floating Android assistant overlay bridge (`minerva/assist`, see AssistService.kt).
  final _assistBridge = AssistOverlayBridge();

  /// Shared speaker/mic arbiter across all connected desktop Minervas.
  final _floor = AudioFloor();

  /// Persistent silent Android notification shown while Minerva is actively listening.
  final _listeningNotification = ListeningNotificationController();

  final _sessions = <RemoteHostSession>[];
  final _displayListeners = <String, VoidCallback>{};
  final _sessionListeners = <String, VoidCallback>{};
  final _hadDisplay = <String, bool>{};
  final _sessionsVersion = ValueNotifier<int>(0);

  bool _loaded = false;
  bool _overlayActive = false;
  int _overlaySessionId = 0;
  BorderRadius _cornerRadii = BorderRadius.zero;

  /// Adding another host via QR scanner while keeping existing sessions alive.
  bool _addingHost = false;

  /// A pairing in progress: waiting for the user to allow this phone on the desktop.
  PairingClient? _pairing;

  /// In multi-host mode, which host's display view is currently focused full-screen (null = multi-orb).
  String? _focusedDisplayHostId;

  /// An assist launch that came before pairings were loaded.
  bool _assistPending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _links.setMethodCallHandler((call) async {
      if (call.method == 'link' && call.arguments is String) _pair(call.arguments as String);
    });
    _assistBridge.setHandler(
      onShow: (_, screenSize, cornerRadii) => _onAssistShow(screenSize, cornerRadii),
      onCornersChanged: _onAssistCorners,
      onHide: (suspend) => _onAssistHide(suspend),
      onAppResumed: (fromAssist, _) => _onMainAppResumed(fromAssist: fromAssist),
      onAppClosed: () => unawaited(_suspendAllSessions()),
      onLegacyAssist: () => _listenNow(unmute: true),
    );
    _listeningNotification.setOnMuteRequested(_muteAllListening);
    _floor.addListener(_syncListeningNotification);
    languageSetting.addListener(_syncListeningNotification);
    assistantNameSetting.addListener(_syncListeningNotification);
    unawaited(_load());
  }

  Future<File> _pairingFile() async =>
      File('${(await getApplicationSupportDirectory()).path}/remote.json');

  List<PhoneHostConfig> get _configs => [for (final s in _sessions) s.config];

  String? get _primaryHostId => PhoneHostStore.primaryHostId(_configs);

  Future<void> _persistHosts() async {
    try {
      await PhoneHostStore.save(await _pairingFile(), _configs);
    } catch (e) {
      debugPrint('could not save the pairings: $e');
    }
  }

  Future<void> _load() async {
    final initialAssist = await _assistBridge.readInitial();
    if (initialAssist.assist || initialAssist.overlayActive) _assistPending = true;
    _overlayActive = initialAssist.overlayActive;
    _cornerRadii = initialAssist.cornerRadii;
    _applySystemChrome(overlay: _overlayActive);
    try {
      final hosts = await PhoneHostStore.load(await _pairingFile());
      for (final h in hosts) {
        _attachSession(h);
      }
      _syncGlobalSettingOwnership();
    } catch (e) {
      debugPrint('could not read the pairing: $e');
    }
    if (_assistPending && _sessions.isNotEmpty) {
      _assistPending = false;
      _listenNow(unmute: true);
    }
    if (mounted) {
      setState(() => _loaded = true);
      _sessionsVersion.value++;
    }
    String? initial;
    try {
      initial = await _links.invokeMethod<String>('initial');
    } on MissingPluginException {
      // No native link handler on this platform.
    }
    if (initial != null) {
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) await _pair(initial);
    }
  }

  /// Pairs with the desktop in [link] (scanned here, pasted, or opened from outside) once the user
  /// confirms it. Multiple desktops can be paired side by side; duplicate `(relay, key)` pairings
  /// are ignored with a notice.
  Future<bool> _pair(String link, {String? name}) async {
    final p = RemoteProtocol.parsePairingLink(link);
    if (p == null) return false;
    if (_pairing != null) return true;
    if (PhoneHostStore.containsPairing(_configs, relay: p.relay, key: p.key)) {
      if (mounted) _tell(AppLocalizations.of(context).remoteHostsAlreadyPaired);
      return true;
    }

    final defaultName = PhoneHostStore.defaultNameFor(_configs);
    final chosenName = await _confirmPairing(
      p.relay,
      initialName: PhoneHostStore.cleanName(name, fallback: defaultName),
      showNameField: _sessions.isNotEmpty || (name != null && name.trim().isNotEmpty),
    );
    if (chosenName == null || !mounted) return true;
    final hostName = PhoneHostStore.cleanName(chosenName, fallback: defaultName);

    if (!p.once) {
      // A desktop from before one-time codes: its key is the room's.
      await _addPairedHost(name: hostName, relay: p.relay, key: p.key);
      return true;
    }

    String? deviceKey;
    final c = PairingClient(
      relay: p.relay,
      key: p.key,
      onPaired: (k) async {
        deviceKey = k;
        final cfg = PhoneHostConfig(
          id: PhoneHostConfig.newHostId(),
          name: hostName,
          relay: p.relay,
          key: k,
        );
        await PhoneHostStore.save(await _pairingFile(), [..._configs, cfg]);
      },
    );
    c.addListener(() {
      if (_pairing != c) return;
      switch (c.outcome) {
        case PairingOutcome.paired:
          _endPairing();
          if (deviceKey != null) {
            unawaited(_addPairedHost(name: hostName, relay: p.relay, key: deviceKey!));
          }
        case PairingOutcome.denied:
          _endPairing();
          if (mounted) _tell(AppLocalizations.of(context).pairDenied);
        case PairingOutcome.waiting:
          if (mounted) setState(() {});
      }
    });
    setState(() {
      _addingHost = false;
      _pairing = c;
    });
    return true;
  }

  Future<void> _addPairedHost({required String name, required String relay, required String key}) async {
    if (PhoneHostStore.containsPairing(_configs, relay: relay, key: key)) return;
    final cfg = PhoneHostConfig(
      id: PhoneHostConfig.newHostId(),
      name: name,
      relay: relay,
      key: key,
    );
    _attachSession(cfg);
    _syncGlobalSettingOwnership();
    await _persistHosts();
    if (!mounted) return;
    setState(() {
      _addingHost = false;
      _loaded = true;
    });
    _sessionsVersion.value++;
  }

  void _endPairing() {
    final c = _pairing;
    if (c == null) return;
    // Its last message (paired_ok) still has to go out.
    Timer(const Duration(milliseconds: 500), c.dispose);
    if (mounted) {
      setState(() => _pairing = null);
    } else {
      _pairing = null;
    }
  }

  /// Asks the user to confirm pairing (and optionally pick a name when adding a 2nd+ computer).
  /// Returns the chosen name, or null if cancelled.
  Future<String?> _confirmPairing(String relay, {required String initialName, required bool showNameField}) =>
      showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _ConfirmPairingDialog(
          relay: relay,
          initialName: initialName,
          showNameField: showNameField,
        ),
      );

  void _tell(String text) =>
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  void _attachSession(PhoneHostConfig config, {int? replaceAt}) {
    final isPrimary = replaceAt == 0 || (replaceAt == null && _sessions.isEmpty);
    final a = RemoteAssistant(
      relay: config.relay,
      key: config.key,
      floor: _floor,
      hostId: config.id,
      syncGlobalSettings: isPrimary,
    )
      ..onRekey = (newKey) async {
        // The desktop replaced a device key that was once shown on a screen.
        final idx = _sessions.indexWhere((s) => s.config.id == config.id);
        if (idx < 0) return;
        final updated = _sessions[idx].config.copyWith(key: newKey);
        _sessions[idx].config = updated;
        await _persistHosts();
        Timer(const Duration(milliseconds: 500), () {
          if (!mounted) return;
          final cur = _sessions.indexWhere((s) => s.config.id == config.id && s.assistant.key == config.key);
          if (cur >= 0) _reconnectSession(cur, updated);
        });
      }
      ..onNeedFullScreenDisplay = _assistBridge.expandForDisplay
      ..onPhoneToolStart = _assistBridge.hideForPhoneControl;
    if (_assistBridge.fallbackScreenSize != Size.zero) {
      a.setDisplaySize(_assistBridge.fallbackScreenSize);
    }
    a.start();

    final session = RemoteHostSession(config: config, assistant: a);
    _hadDisplay[config.id] = !a.display.isEmpty;
    void onDisplayChange() {
      final hasNow = !a.display.isEmpty;
      final hadBefore = _hadDisplay[config.id] ?? false;
      _hadDisplay[config.id] = hasNow;
      if (!mounted) return;
      if (hasNow && !hadBefore && _sessions.length >= 2) {
        setState(() => _focusedDisplayHostId = config.id);
      } else if (!hasNow && _focusedDisplayHostId == config.id) {
        setState(() => _focusedDisplayHostId = null);
      }
    }

    _displayListeners[config.id] = onDisplayChange;
    a.display.addListener(onDisplayChange);
    _sessionListeners[config.id] = _syncListeningNotification;
    a.addListener(_syncListeningNotification);

    if (replaceAt != null) {
      _sessions[replaceAt] = session;
    } else {
      _sessions.add(session);
    }
    _syncListeningNotification();
  }

  void _reconnectSession(int idx, PhoneHostConfig updated) {
    final old = _sessions[idx];
    final listener = _displayListeners.remove(old.config.id);
    if (listener != null) old.assistant.display.removeListener(listener);
    final sessionListener = _sessionListeners.remove(old.config.id);
    if (sessionListener != null) old.assistant.removeListener(sessionListener);
    old.assistant.dispose();
    _attachSession(updated, replaceAt: idx);
    _syncGlobalSettingOwnership();
    _syncListeningNotification();
    if (mounted) setState(() {});
    _sessionsVersion.value++;
  }

  void _syncGlobalSettingOwnership() {
    final primaryId = _primaryHostId;
    for (final s in _sessions) {
      s.assistant.syncGlobalSettings = s.config.id == primaryId;
    }
  }

  Future<void> _setPrimaryHost(String id) async {
    if (!_sessions.any((s) => s.config.id == id)) return;
    for (final s in _sessions) {
      s.config = s.config.copyWith(primary: s.config.id == id);
    }
    _syncGlobalSettingOwnership();
    final primary = _sessions.where((s) => s.config.id == id).firstOrNull;
    if (primary != null && primary.assistant.settingsKnown) {
      assistantNameSetting.value = primary.assistant.assistantName;
    }
    await _persistHosts();
    if (mounted) setState(() {});
    _sessionsVersion.value++;
  }

  Future<void> _renameHost(String id, String name) async {
    final idx = _sessions.indexWhere((s) => s.config.id == id);
    if (idx < 0) return;
    final clean = PhoneHostStore.cleanName(name, fallback: _sessions[idx].config.name);
    _sessions[idx].config = _sessions[idx].config.copyWith(name: clean);
    await _persistHosts();
    if (mounted) setState(() {});
    _sessionsVersion.value++;
  }

  Future<void> _removeHost(String id) async {
    final idx = _sessions.indexWhere((s) => s.config.id == id);
    if (idx < 0) return;
    final removed = _sessions.removeAt(idx);
    final listener = _displayListeners.remove(id);
    if (listener != null) removed.assistant.display.removeListener(listener);
    final sessionListener = _sessionListeners.remove(id);
    if (sessionListener != null) removed.assistant.removeListener(sessionListener);
    _hadDisplay.remove(id);
    removed.assistant.dispose();
    if (_focusedDisplayHostId == id) _focusedDisplayHostId = null;
    if (_sessions.isEmpty) unawaited(_floor.shutdown());
    _syncGlobalSettingOwnership();
    _syncListeningNotification();
    await _persistHosts();
    if (mounted) setState(() {});
    _sessionsVersion.value++;
  }

  /// Ensures [hostId] is the sole unmuted Minerva (muting every other connected Minerva).
  void _soloMic(String hostId) {
    final target = _sessions.where((s) => s.config.id == hostId).firstOrNull?.assistant;
    if (target == null || !target.ready) return;
    if (target.micMuted) {
      target.toggleMicMute();
      return;
    }
    for (final s in _sessions) {
      final a = s.assistant;
      if (a.ready && s.config.id != hostId && !a.micMuted) a.toggleMicMute();
    }
  }

  void _openHostsManager() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteHostsPage(
          sessionsListenable: _sessionsVersion,
          getSessions: () => List.unmodifiable(_sessions),
          onAddByQr: () {
            if (mounted) setState(() => _addingHost = true);
          },
          onAddByLink: (link, {String? name}) => _pair(link, name: name),
          onRename: _renameHost,
          onRemove: _removeHost,
          onSetPrimary: _setPrimaryHost,
        ),
      ),
    );
  }

  void _applySystemChrome({required bool overlay}) {
    if (overlay) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarContrastEnforced: false,
        systemStatusBarContrastEnforced: false,
      ));
    } else {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values));
      // True black bars around full-screen true black screens, so an OLED screen switches them off.
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        statusBarColor: Colors.black,
        systemNavigationBarColor: Colors.black,
        systemNavigationBarDividerColor: Colors.black,
      ));
    }
  }

  void _onAssistShow(Size screenSize, BorderRadius cornerRadii) {
    if (screenSize != Size.zero) {
      for (final s in _sessions) {
        s.assistant.setDisplaySize(screenSize);
      }
    }
    _applySystemChrome(overlay: true);
    if (mounted) {
      Navigator.of(context).popUntil((r) => r.isFirst);
      setState(() {
        _overlayActive = true;
        _overlaySessionId++;
        if (cornerRadii != BorderRadius.zero) _cornerRadii = cornerRadii;
      });
    } else {
      _overlayActive = true;
      if (cornerRadii != BorderRadius.zero) _cornerRadii = cornerRadii;
    }
    _listenNow(unmute: true);
  }

  void _onAssistCorners(BorderRadius cornerRadii) {
    if (mounted && cornerRadii != _cornerRadii) {
      setState(() => _cornerRadii = cornerRadii);
    } else {
      _cornerRadii = cornerRadii;
    }
  }

  void _onAssistHide(bool suspend) {
    if (mounted && _overlayActive) {
      setState(() => _overlayActive = false);
    } else {
      _overlayActive = false;
    }
    if (suspend) unawaited(_suspendAllSessions());
  }

  void _toggleMicFromOverlay() {
    final primary = AssistOverlayBridge.selectPrimarySession(
      _sessions,
      primaryHostId: _primaryHostId,
    )?.assistant;
    if (primary != null && primary.ready) {
      primary.toggleMicMute();
      return;
    }
    final ready = [for (final s in _sessions) if (s.assistant.ready) s.assistant];
    if (ready.isEmpty) return;
    final listening = [for (final a in ready) if (!a.micMuted) a];
    if (listening.isNotEmpty) {
      for (final a in listening) {
        a.toggleMicMute();
      }
    } else {
      ready.first.toggleMicMute();
    }
  }

  void _confirmOwnerFromOverlay() {
    for (final s in _sessions) {
      if (s.assistant.ready && s.assistant.foreignVoice) s.assistant.confirmOwner();
    }
  }

  void _cancelListeningFromOverlay() {
    for (final s in _sessions) {
      if (s.assistant.ready && (s.assistant.foreignVoice || s.assistant.canCancelListening)) {
        s.assistant.cancelListening();
      }
    }
  }

  void _resumeSessions({bool fromAssist = false}) {
    for (final s in _sessions) {
      s.assistant.resumed();
    }
    if (fromAssist) _listenNow(unmute: true);
  }

  void _onMainAppResumed({bool fromAssist = false}) {
    _applySystemChrome(overlay: false);
    if (mounted && _overlayActive) {
      setState(() => _overlayActive = false);
    } else {
      _overlayActive = false;
    }
    _resumeSessions(fromAssist: fromAssist);
  }

  void _syncListeningNotification() {
    unawaited(_listeningNotification.sync(
      audioRunning: _floor.backend.running && !_floor.isInterrupted,
      sessions: [
        for (final s in _sessions)
          ListeningSessionSnapshot(
            ready: s.assistant.ready,
            micMuted: s.assistant.micMuted,
            muted: s.assistant.muted,
            wakeActive: s.assistant.wakeActive,
            assistantName: s.assistant.assistantName,
          ),
      ],
    ));
  }

  void _muteAllListening() {
    for (final s in _sessions) {
      final a = s.assistant;
      if (a.ready && !a.micMuted) a.toggleMicMute();
    }
    _syncListeningNotification();
  }

  Future<void> _suspendAllSessions() async {
    await _listeningNotification.hide();
    for (final s in _sessions) {
      await s.assistant.suspend();
    }
    await _floor.shutdown();
    _syncListeningNotification();
  }

  void _listenNow({bool unmute = false}) {
    if (_sessions.isEmpty) {
      _assistPending = true;
      return;
    }
    AssistOverlayBridge.activateForAssist(
      _sessions,
      primaryHostId: _primaryHostId,
      unmute: unmute,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resumeSessions();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _assistBridge.clearHandler();
    _floor.removeListener(_syncListeningNotification);
    languageSetting.removeListener(_syncListeningNotification);
    assistantNameSetting.removeListener(_syncListeningNotification);
    _listeningNotification.dispose();
    for (final s in _sessions) {
      final listener = _displayListeners.remove(s.config.id);
      if (listener != null) s.assistant.display.removeListener(listener);
      final sessionListener = _sessionListeners.remove(s.config.id);
      if (sessionListener != null) s.assistant.removeListener(sessionListener);
      s.assistant.dispose();
    }
    _sessions.clear();
    _floor.dispose();
    _pairing?.dispose();
    _sessionsVersion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const Scaffold(
        backgroundColor: Colors.transparent,
        body: SizedBox.shrink(),
      );
    }
    if (_overlayActive) {
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: AssistOverlayScreen(
          key: ValueKey(_overlaySessionId),
          sessions: _sessions,
          primaryHostId: _primaryHostId,
          cornerRadii: _cornerRadii,
          onToggleMic: _toggleMicFromOverlay,
          onConfirmOwner: _confirmOwnerFromOverlay,
          onCancelListening: _cancelListeningFromOverlay,
          onExpand: () => unawaited(_assistBridge.expand()),
          onDismiss: () => unawaited(_assistBridge.dismiss()),
        ),
      );
    }
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: _pairing != null
            ? _PairingWait(pairing: _pairing!, onCancel: _endPairing)
            : _sessions.isEmpty || _addingHost
                ? _PairScreen(
                    onCode: _pair,
                    onCancel: _sessions.isEmpty ? null : () => setState(() => _addingHost = false),
                  )
                : _sessions.length == 1
                    ? _buildSingleHost(_sessions.single)
                    : RemoteMultiView(
                        sessions: _sessions,
                        focusedDisplayHostId: _focusedDisplayHostId,
                        onFocusDisplay: (id) => setState(() => _focusedDisplayHostId = id),
                        onOpenHosts: _openHostsManager,
                        onSoloMic: _soloMic,
                        primaryHostListenable: _sessionsVersion,
                        onSetPrimary: _setPrimaryHost,
                      ),
      ),
    );
  }

  /// Single-host screen: 100 % identical to the original single-Minerva UI, with an entry in the
  /// overflow menu to manage or add more computers.
  Widget _buildSingleHost(RemoteHostSession session) {
    final a = session.assistant;
    return ListenableBuilder(
      listenable: Listenable.merge([a, a.display, a.projects]),
      builder: (context, _) => LayoutBuilder(builder: (context, box) {
        // The display is the screen minus the status bar.
        a.setDisplaySize(Size(box.maxWidth, box.maxHeight - 52));
        return MainView(
          assistant: a,
          compactOrb: 96,
          orbTap: a.ready,
          background: Colors.black,
          leading: a.ready
              ? Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: UsageRings(monitor: a.usage, dialSize: 34),
                )
              : null,
          actions: [
            if (a.ready) ProactiveTriggerButton(assistant: a),
            _ProjectsButton(assistant: a),
            IconButton(
              tooltip: AppLocalizations.of(context).settings,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 38, height: 38),
              style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              icon: const Icon(Icons.tune, color: Colors.white54),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => RemoteSettingsPage(assistant: a)),
              ),
            ),
            PopupMenuButton<String>(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 38, height: 38),
              style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              icon: const Icon(Icons.more_vert, color: Colors.white54),
              onSelected: (v) {
                if (v == 'hosts') _openHostsManager();
                if (v == 'unpair') unawaited(_removeHost(session.config.id));
                if (v == 'control') {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => PhoneControlPage(assistant: a)),
                  );
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(value: 'hosts', child: Text(AppLocalizations.of(context).remoteHostsTitle)),
                if (PhoneControl.supported)
                  PopupMenuItem(value: 'control', child: Text(AppLocalizations.of(context).phoneControl)),
                PopupMenuItem(value: 'unpair', child: Text(AppLocalizations.of(context).unpair)),
              ],
            ),
          ],
        );
      }),
    );
  }
}

/// Opens the desktop's projects and workers ([RemoteProjectsPage]); its badge counts the workers
/// running now.
class _ProjectsButton extends StatelessWidget {
  const _ProjectsButton({required this.assistant});

  final RemoteAssistant assistant;

  @override
  Widget build(BuildContext context) {
    final a = assistant;
    // A desktop from before the projects board only says how many jobs run.
    final running = a.projects.known ? a.projects.runningCount : a.backgroundJobs;
    return IconButton(
      tooltip: AppLocalizations.of(context).projectsPage,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 38, height: 38),
      style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      icon: Badge(
        isLabelVisible: a.ready && running > 0,
        backgroundColor: kPresenceWorkerAccent,
        textColor: Colors.black,
        label: Text('$running'),
        child: Icon(Icons.folder_outlined, color: running > 0 && a.ready ? kPresenceWorkerAccent : Colors.white54),
      ),
      onPressed: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => RemoteProjectsPage(assistant: a)),
      ),
    );
  }
}

/// Not paired yet (or adding another computer): scan the QR code that Minerva shows on the desktop.
class _PairScreen extends StatefulWidget {
  const _PairScreen({required this.onCode, this.onCancel});

  final Future<bool> Function(String link) onCode;
  final VoidCallback? onCancel;

  @override
  State<_PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<_PairScreen> {
  bool _scanning = false;
  bool _busy = false;
  String? _note;

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_busy) return;
    for (final b in capture.barcodes) {
      final v = b.rawValue;
      if (v == null) continue;
      _busy = true;
      final ok = await widget.onCode(v);
      _busy = false;
      if (!mounted) return;
      // A pairing code stops the camera, whether the user confirmed it or not.
      setState(() => ok ? _scanning = false : _note = AppLocalizations.of(context).notMinervaCode);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.onCancel != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: widget.onCancel,
                icon: const Icon(Icons.arrow_back, size: 18),
                label: Text(l.cancel),
              ),
            )
          else
            const SizedBox(height: 24),
          Text('Minerva', textAlign: TextAlign.center,
              style: t.headlineMedium?.copyWith(color: kAccent, letterSpacing: 4)),
          const SizedBox(height: 16),
          Text(l.pairScreenInstructions,
              textAlign: TextAlign.center, style: t.bodyLarge),
          const SizedBox(height: 8),
          Text(l.pairScreenNote,
              textAlign: TextAlign.center, style: t.bodySmall?.copyWith(color: Colors.white54)),
          const SizedBox(height: 24),
          Expanded(
            child: _scanning
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: MobileScanner(onDetect: _onDetect),
                  )
                : Center(
                    child: FilledButton.icon(
                      onPressed: () => setState(() => _scanning = true),
                      icon: const Icon(Icons.qr_code_scanner),
                      label: Text(l.scanCode),
                    ),
                  ),
          ),
          if (_note != null) ...[
            const SizedBox(height: 12),
            Text(_note!, textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: Colors.redAccent)),
          ],
        ],
      ),
    );
  }
}

/// Paired from a one-time code: waiting for the user to allow this phone on the desktop, with the
/// code both screens show.
class _PairingWait extends StatelessWidget {
  const _PairingWait({required this.pairing, required this.onCancel});

  final PairingClient pairing;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: pairing,
      builder: (context, _) {
        final code = pairing.code;
        return Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Minerva', textAlign: TextAlign.center,
                  style: t.headlineMedium?.copyWith(color: kAccent, letterSpacing: 4)),
              const SizedBox(height: 32),
              if (code == null)
                Text(pairing.online ? l.remoteWaitingHost : l.remoteConnecting,
                    textAlign: TextAlign.center, style: t.bodyLarge)
              else ...[
                Text(l.pairWaitingCode, textAlign: TextAlign.center, style: t.bodyLarge),
                const SizedBox(height: 24),
                Text(code, textAlign: TextAlign.center,
                    style: t.displaySmall?.copyWith(fontFamily: 'monospace', letterSpacing: 4)),
              ],
              const SizedBox(height: 32),
              Center(child: TextButton(onPressed: onCancel, child: Text(l.cancel))),
            ],
          ),
        );
      },
    );
  }
}


class _ConfirmPairingDialog extends StatefulWidget {
  const _ConfirmPairingDialog({
    required this.relay,
    required this.initialName,
    required this.showNameField,
  });

  final String relay;
  final String initialName;
  final bool showNameField;

  @override
  State<_ConfirmPairingDialog> createState() => _ConfirmPairingDialogState();
}

class _ConfirmPairingDialogState extends State<_ConfirmPairingDialog> {
  late final _nameCtrl = TextEditingController(text: widget.initialName);

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    return AlertDialog(
      title: Text(l.pairConfirmTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l.pairConfirmBody),
          if (widget.showNameField) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: InputDecoration(
                labelText: l.remoteHostsNameLabel,
                hintText: l.remoteHostsNameHint,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Text(l.pairConfirmRelay(RemoteProtocol.relayHost(widget.relay)),
              style: t.bodySmall?.copyWith(fontFamily: 'monospace')),
          if (!RemoteProtocol.isDefaultRelay(widget.relay)) ...[
            const SizedBox(height: 8),
            Text(l.pairConfirmForeignRelay, style: t.bodyMedium?.copyWith(color: Colors.orangeAccent)),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, _nameCtrl.text), child: Text(l.pairConfirmAction)),
      ],
    );
  }
}
