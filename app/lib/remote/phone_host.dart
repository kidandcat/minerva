import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../display/display_controller.dart' show VaultSubmission;
import '../display/display_runner.dart';
import 'pairing.dart';
import 'protocol.dart';
import 'remote_link.dart';

/// The desktop's side of the phone remote ("Mac callado"): while a phone is connected, the
/// phone is the mic, the speaker and the display, and the desktop only does the processing.
///
/// The [Assistant] sets the callbacks, routes the voice and the display calls here while
/// [active], and keeps feeding [record] so the display can move to whichever side is in use.
class PhoneHost extends ChangeNotifier {
  PhoneHost({required String relay, required String key, required this.playRate, required this.log})
      : link = RemoteLink(relay: relay, key: key, role: 'host') {
    link.addListener(notifyListeners);
    _subs
      ..add(link.messages.listen(_onMessage))
      ..add(link.audio.listen((a) {
        if (active && a.$1 == RemoteProtocol.kindMic) onMic?.call(a.$2);
      }));
    link.start();
  }

  final RemoteLink link;

  /// Sample rate of the voice frames sent to the phone.
  final int playRate;

  /// What built the desktop's display; replayed on the phone when it joins.
  final DisplayLog log;

  final _subs = <StreamSubscription<Object?>>[];

  /// A phone is connected and has said hello: route voice and display to it.
  bool active = false;

  /// The phone's display, in logical pixels.
  double width = 0, height = 0;
  String platform = '';

  /// The phone control's setup on the phone ({accessibility, screenshots, sdk}), or null
  /// when its app has none (see PhoneTools).
  Map<String, dynamic>? control;

  void Function(Float32List samples)? onMic;
  void Function(String text)? onEvent;

  /// The user tapped the home button on the phone: its view is gone.
  void Function()? onHome;

  /// A credential the user typed in a vault form on the phone (for the vault, not the brain).
  void Function(VaultSubmission submission)? onVault;

  /// The user changed settings on the phone (any of the keys of [pushSettings]).
  void Function(Map<String, dynamic> settings)? onSettings;

  /// The user tapped the blue-mode fingerprint button on the phone to confirm they are the owner.
  void Function()? onConfirmOwner;

  /// The user tapped the red cancel button on the phone to exit blue mode and discard what was heard.
  void Function()? onCancelListening;

  /// The user muted or unmuted the microphone from the phone (a tap on the orb): the same mute as
  /// the desktop's space bar.
  void Function(bool on)? onMicMute;

  /// The user toggled a to-do checkbox on the phone.
  void Function(int id, bool done)? onTodoDone;

  /// The user tapped Launch on a proactive proposal card on the phone.
  void Function(int id)? onProactiveLaunch;

  /// The user dismissed a proactive proposal card on the phone.
  void Function(int id)? onProactiveDismiss;

  /// The user tapped a proactive suggestions lightbulb button on the phone (globally when
  /// [project] is null, or scoped exclusively to [project]).
  void Function(String? project)? onProactiveTrigger;

  /// The user tapped a pending project view row on the phone to open it as a `show` view.
  void Function(int id)? onProjectViewOpen;

  /// The user dismissed a pending project view on the phone.
  void Function(int id)? onProjectViewDismiss;


  /// The phone's app can take a new device key ([PhoneRekey]), from its hello.
  bool canRekey = false;

  /// The phone saved the device key sent with [rekey]: both move to the new room.
  void Function()? onRekeyed;

  /// The phone finished playing everything it was sent.
  void Function()? onIdle;
  void Function()? onJoin;
  void Function()? onLeave;

  // Voice.
  int _sent = 0;
  bool playing = false;
  bool paused = false;

  // Display calls waiting for the phone's result.
  int _nextId = 0;
  final _pending = <int, Completer<Map<String, dynamic>?>>{};

  String _lastState = '';
  String _lastSettings = '';
  String _lastUsage = '';
  String _lastProjects = '';
  Timer? _partialTimer;
  (String, String)? _partial;

  void _onMessage(Map<String, dynamic> m) {
    switch (m['t']) {
      case 'peer':
        if (m['up'] == true) {
          _sent = 0;
          playing = false;
          paused = false;
          link.send({'t': 'hello', 'rate': playRate});
        } else if (active) {
          _leave();
        }
      case 'hello':
        width = (m['w'] as num?)?.toDouble() ?? 0;
        height = (m['h'] as num?)?.toDouble() ?? 0;
        platform = '${m['platform'] ?? ''}';
        control = (m['control'] as Map?)?.cast<String, dynamic>();
        canRekey = m[PhoneRekey.capability] == true;
        if (!active) {
          active = true;
          _lastState = '';
          _lastSettings = '';
          _lastUsage = '';
          _lastProjects = '';
          link.send({'t': 'reset'});
          log.replay((name, args) => link.send({'t': 'tool', 'name': name, 'args': args}));
          debugPrint('phone joined (${width.round()}×${height.round()} $platform)');
          onJoin?.call();
        }
        notifyListeners();
      case 'control':
        control = {...m}..remove('t');
        notifyListeners();
      case 'result':
        _pending.remove(m['id'])?.complete(m);
      case 'idle':
        final n = (m['n'] as num?)?.toInt() ?? 0;
        if (playing && n >= _sent) {
          playing = false;
          paused = false;
          onIdle?.call();
        }
      case 'event':
        // Only what the phone's display makes (see DisplayController.handleAction).
        final text = m['text'];
        if (active && text is String && text.length < 8000 && (text.startsWith('[display] ') || text.startsWith('[page] '))) {
          onEvent?.call(text);
        }
      case 'home':
        if (active) onHome?.call();
      case 'vault':
        final submission = VaultSubmission.fromJson(m);
        if (active && submission != null) onVault?.call(submission);
      case 'set':
        if (active) onSettings?.call(m);
      case 'confirm_owner':
        if (active) onConfirmOwner?.call();
      case 'cancel_listening':
        if (active) onCancelListening?.call();
      case 'mic_mute':
        if (active) onMicMute?.call(m['on'] == true);
      case 'todo_done':
        final id = (m['id'] as num?)?.toInt();
        if (active && id != null) onTodoDone?.call(id, m['done'] != false);
      case 'proactive_launch':
        final id = (m['id'] as num?)?.toInt();
        if (active && id != null) onProactiveLaunch?.call(id);
      case 'proactive_dismiss':
        final id = (m['id'] as num?)?.toInt();
        if (active && id != null) onProactiveDismiss?.call(id);
      case 'proactive_trigger':
        if (active) {
          final raw = m['project'];
          final project = raw is String && raw.trim().isNotEmpty ? raw.trim() : null;
          onProactiveTrigger?.call(project);
        }
      case 'project_view_open':
        final id = (m['id'] as num?)?.toInt();
        if (active && id != null) onProjectViewOpen?.call(id);
      case 'project_view_dismiss':
        final id = (m['id'] as num?)?.toInt();
        if (active && id != null) onProjectViewDismiss?.call(id);
      case 'rekey_ok':
        if (active) onRekeyed?.call();
    }
  }

  /// A message from the phone, as if it came over the link.
  @visibleForTesting
  void handleMessage(Map<String, dynamic> m) => _onMessage(m);

  void _leave() {
    active = false;
    playing = false;
    paused = false;
    control = null;
    for (final c in _pending.values) {
      c.complete(null);
    }
    _pending.clear();
    debugPrint('phone left');
    onLeave?.call();
    notifyListeners();
  }

  // ---------------------------------------------------------------- voice

  void sendVoice(Float32List samples) {
    if (!active || samples.isEmpty) return;
    _sent++;
    playing = true;
    link.sendAudio(RemoteProtocol.kindVoice, samples);
  }

  void pauseVoice() {
    if (!active || !playing || paused) return;
    paused = true;
    link.send({'t': 'pause'});
  }

  void resumeVoice() {
    if (!active || !paused) return;
    paused = false;
    link.send({'t': 'resume'});
  }

  void stopVoice({bool bargeIn = false}) {
    playing = false;
    paused = false;
    if (active) link.send({'t': 'stop', if (bargeIn) 'barge_in': true});
  }

  // ---------------------------------------------------------------- display

  /// Runs a display tool on the phone; null when it did not answer in time or left.
  Future<Map<String, dynamic>?> call(String name, Map<String, dynamic> args,
      {Duration timeout = const Duration(seconds: 10)}) {
    if (!active) return Future.value(null);
    final id = ++_nextId;
    final c = Completer<Map<String, dynamic>?>();
    _pending[id] = c;
    link.send({'t': 'tool', 'id': id, 'name': name, 'args': args});
    return c.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      return null;
    });
  }

  /// Streams partial tool input to the phone (throttled: it is the whole JSON every time).
  void partial(String name, String json) {
    if (!active) return;
    _partial = (name, json);
    _partialTimer ??= Timer(const Duration(milliseconds: 120), _flushPartial);
  }

  void _flushPartial() {
    _partialTimer = null;
    final p = _partial;
    _partial = null;
    if (p != null && active) link.send({'t': 'partial', 'name': p.$1, 'json': p.$2});
  }

  void cancelPartial() {
    _partialTimer?.cancel();
    _partialTimer = null;
    _partial = null;
    if (active) link.send({'t': 'cancel_partial'});
  }

  // ---------------------------------------------------------------- confirming the owner

  /// Gives up on the `confirm` call in progress (its fingerprint prompt or PIN pad closes).
  void cancelConfirm() {
    if (active) link.send({'t': 'confirm_cancel'});
  }


  /// Gives the phone a new device key ([PhoneRekey]); it answers `rekey_ok` once saved.
  void rekey(String key) {
    if (active) link.send({'t': 'rekey', 'key': key});
  }

  // ---------------------------------------------------------------- state

  /// Sends the assistant's state to the phone when it changed.
  void pushState(Map<String, Object?> state) {
    if (!active) return;
    final json = jsonEncode({'t': 'state', ...state});
    if (json == _lastState) return;
    _lastState = json;
    link.send(jsonDecode(json) as Map<String, Object?>);
  }

  /// Sends the settings to the phone when they changed.
  void pushSettings(Map<String, Object?> settings) {
    if (!active) return;
    final json = jsonEncode({'t': 'settings', ...settings});
    if (json == _lastSettings) return;
    _lastSettings = json;
    link.send(jsonDecode(json) as Map<String, Object?>);
  }

  /// Sends the providers' plan usage to the phone when it changed.
  void pushUsage(List<Map<String, Object?>> providers) {
    if (!active) return;
    final json = jsonEncode({'t': 'usage', 'providers': providers});
    if (json == _lastUsage) return;
    _lastUsage = json;
    link.send(jsonDecode(json) as Map<String, Object?>);
  }

  /// Sends the projects and workers board to the phone when it changed (see SentProjects).
  void pushProjects(Map<String, Object?> board) {
    if (!active) return;
    final json = jsonEncode({'t': 'projects', ...board});
    if (json == _lastProjects) return;
    _lastProjects = json;
    link.send(jsonDecode(json) as Map<String, Object?>);
  }

  Future<void> close() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _partialTimer?.cancel();
    link.removeListener(notifyListeners);
    await link.close();
    for (final c in _pending.values) {
      c.complete(null);
    }
    _pending.clear();
    active = false;
  }
}
