import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../app/settings.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import 'remote_multi_view.dart';

/// Dart side of Android's Gemini-style floating assistant overlay (`minerva/assist`, see
/// `AssistService.kt`, `AssistOverlayView.kt` and `MinervaEngine.kt`).
///
/// Streams live assistant state snapshots to the native `VoiceInteractionSession` window while
/// active, expands to full-screen `MainActivity` only on user request or when Minerva sends a
/// visual display view (`show`/`html`/`graph`/`form`/`video`), and hides the overlay cleanly when
/// Minerva runs `phone_*` control tools so accessibility reads and taps are never obstructed.
class AssistOverlayBridge {
  AssistOverlayBridge({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('minerva/assist');

  final MethodChannel _channel;

  bool _active = false;
  bool _fromKeyguard = false;
  Size _fallbackScreenSize = Size.zero;
  String? _lastSentJson;

  /// Whether Android's floating assistant overlay is currently visible.
  bool get active => _active;

  /// Whether the current overlay session was launched over the Android lock screen.
  bool get fromKeyguard => _fromKeyguard;

  /// Logical phone screen size reported by Android so headless `hello` carries accurate bounds.
  Size get fallbackScreenSize => _fallbackScreenSize;

  /// Reads the launch metadata from native (`initial`), supporting both the structured map
  /// returned by `MinervaEngine` and legacy boolean responses in tests.
  Future<({bool assist, bool overlayActive, bool fromKeyguard, Size screenSize})> readInitial() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('initial');
      if (raw is bool) {
        return (assist: raw, overlayActive: false, fromKeyguard: false, screenSize: Size.zero);
      }
      if (raw is Map) {
        final w = (raw['screenWidth'] as num?)?.toDouble() ?? 0;
        final h = (raw['screenHeight'] as num?)?.toDouble() ?? 0;
        final size = w > 0 && h > 0 ? Size(w, h) : Size.zero;
        final overlay = raw['overlayActive'] == true;
        final keyguard = raw['fromKeyguard'] == true;
        if (size != Size.zero) _fallbackScreenSize = size;
        _active = overlay;
        _fromKeyguard = overlay && keyguard;
        return (
          assist: raw['assist'] == true,
          overlayActive: overlay,
          fromKeyguard: keyguard,
          screenSize: size,
        );
      }
    } on MissingPluginException {
      // Not on Android.
    }
    return (assist: false, overlayActive: false, fromKeyguard: false, screenSize: Size.zero);
  }

  /// Installs the native-to-Dart handler for `minerva/assist` events.
  void setHandler({
    required void Function(bool fromKeyguard, Size screenSize) onShow,
    required void Function(bool suspend) onHide,
    required VoidCallback onToggleMic,
    required VoidCallback onConfirmOwner,
    required void Function(bool fromAssist, bool expanded) onAppResumed,
    required VoidCallback onAppClosed,
    required VoidCallback onLegacyAssist,
  }) {
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? call.arguments as Map : const <Object?, Object?>{};
      switch (call.method) {
        case 'assist_show':
          final fromKeyguard = args['fromKeyguard'] == true;
          final w = (args['screenWidth'] as num?)?.toDouble() ?? 0;
          final h = (args['screenHeight'] as num?)?.toDouble() ?? 0;
          final size = w > 0 && h > 0 ? Size(w, h) : _fallbackScreenSize;
          if (size != Size.zero) _fallbackScreenSize = size;
          _active = true;
          _fromKeyguard = fromKeyguard;
          _lastSentJson = null;
          onShow(fromKeyguard, size);
        case 'assist_hide':
          _active = false;
          _fromKeyguard = false;
          _lastSentJson = null;
          onHide(args['suspend'] == true);
        case 'assist_toggle_mic':
          onToggleMic();
        case 'assist_confirm_owner':
          onConfirmOwner();
        case 'app_resumed':
          final expanded = args['expand'] == true;
          if (expanded) {
            _active = false;
            _fromKeyguard = false;
            _lastSentJson = null;
          }
          onAppResumed(args['fromAssist'] == true, expanded);
        case 'app_closed':
          onAppClosed();
        case 'assist':
          onLegacyAssist();
      }
    });
  }

  void clearHandler() => _channel.setMethodCallHandler(null);

  /// Builds the state snapshot shown by the native floating overlay for [sessions].
  static Map<String, Object?> buildState(
    List<RemoteHostSession> sessions, {
    String? languageOverride,
  }) {
    final locale = languageOverride ?? languageSetting.value ?? '';
    if (sessions.isEmpty) {
      return {
        'paired': false,
        'ready': false,
        'mode': 'idle',
        'wake': false,
        'foreignVoice': false,
        'micMuted': false,
        'muted': false,
        'activity': '',
        'lastHeard': '',
        'linkNote': '',
        'error': null,
        'assistantName': assistantNameSetting.value,
        'workers': 0,
        'multiHostCount': 0,
        'activeHostName': null,
        'locale': locale,
      };
    }

    // Pick the most salient host: currently speaking -> thinking -> first ready unmuted -> first ready -> first.
    final chosen = sessions.where((s) => s.assistant.isSpeaking).firstOrNull ??
        sessions.where((s) => s.assistant.ready && s.assistant.presence.mode == PresenceMode.thinking).firstOrNull ??
        sessions.where((s) => s.assistant.ready && !s.assistant.micMuted && !s.assistant.muted).firstOrNull ??
        sessions.where((s) => s.assistant.ready).firstOrNull ??
        sessions.first;
    final a = chosen.assistant;

    final readySessions = [for (final s in sessions) if (s.assistant.ready) s.assistant];
    final anyReady = readySessions.isNotEmpty;
    final allMicMuted = anyReady && readySessions.every((r) => r.micMuted);
    final allMuted = anyReady && readySessions.every((r) => r.muted);
    final anyForeign = readySessions.any((r) => r.foreignVoice);
    final totalWorkers = readySessions.fold<int>(
      0,
      (sum, r) => sum + (r.projects.known ? r.projects.runningCount : r.backgroundJobs),
    );
    final effectiveMode = a.isSpeaking ? PresenceMode.speaking.name : a.presence.mode.name;

    return {
      'paired': true,
      'ready': anyReady,
      'mode': effectiveMode,
      'wake': a.wakeActive,
      'foreignVoice': anyForeign,
      'micMuted': allMicMuted,
      'muted': allMuted,
      'activity': a.activity,
      'lastHeard': a.lastHeard,
      'linkNote': anyReady ? '' : a.linkNote,
      'error': a.error,
      'assistantName': a.assistantName,
      'workers': totalWorkers,
      'multiHostCount': sessions.length,
      'activeHostName': sessions.length > 1 ? chosen.config.name : null,
      'locale': locale,
    };
  }

  /// Pushes the latest state snapshot to Android's overlay if it is visible and something changed.
  void pushState(List<RemoteHostSession> sessions, {bool force = false}) {
    if (!_active) return;
    final payload = buildState(sessions);
    final encoded = jsonEncode(payload);
    if (!force && encoded == _lastSentJson) return;
    _lastSentJson = encoded;
    unawaited(
      _channel.invokeMethod<void>('state', payload).catchError((Object _) {}),
    );
  }

  /// Opens full-screen `MainActivity` when Minerva sends a visual view (`show`/`html`/`form`/...)
  /// or needs interactive confirmation while the floating overlay is active.
  Future<void> expandForDisplay() async {
    if (!_active) return;
    _active = false;
    _fromKeyguard = false;
    _lastSentJson = null;
    try {
      await _channel.invokeMethod<void>('expand', {'forDisplay': true});
    } catch (_) {
      // Ignored on non-Android platforms or tests without a native handler.
    }
  }

  /// Hides the floating overlay while keeping the voice session alive so `phone_*` accessibility
  /// tools can read and tap the underlying app unobstructed.
  Future<void> hideForPhoneControl() async {
    if (!_active) return;
    _active = false;
    _fromKeyguard = false;
    _lastSentJson = null;
    try {
      await _channel.invokeMethod<void>('hide', {'keepSessionAlive': true});
    } catch (_) {
      // Ignored on non-Android platforms or tests without a native handler.
    }
  }
}
