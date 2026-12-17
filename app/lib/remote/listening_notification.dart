import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../app/settings.dart';
import '../l10n/l10n.dart';

/// Minimal listening snapshot of one paired Minerva session used to decide what Android's
/// persistent listening notification shows.
@immutable
class ListeningSessionSnapshot {
  const ListeningSessionSnapshot({
    required this.ready,
    required this.micMuted,
    required this.muted,
    required this.wakeActive,
    required this.assistantName,
  });

  final bool ready;
  final bool micMuted;
  final bool muted;
  final bool wakeActive;
  final String assistantName;

  /// True while this session is connected and actively listening to the phone microphone.
  bool get isListening => ready && !micMuted && !muted;
}

/// Immutable value describing Android's persistent listening notification while active.
@immutable
class ListeningNotificationState {
  const ListeningNotificationState({
    required this.title,
    required this.text,
    required this.muteLabel,
    required this.wakeMode,
  });

  final String title;
  final String text;
  final String muteLabel;
  final bool wakeMode;

  /// Computes the notification to show for the current audio and session states, or `null` when
  /// the notification must be hidden (microphone inactive/muted, disconnected, or no sessions).
  static ListeningNotificationState? resolve({
    required bool audioRunning,
    required Iterable<ListeningSessionSnapshot> sessions,
    required AppLocalizations l10n,
    required String fallbackName,
  }) {
    if (!audioRunning) return null;
    final listening = [for (final s in sessions) if (s.isListening) s];
    if (listening.isEmpty) return null;

    final wakeMode = listening.any((s) => s.wakeActive);
    final names = <String>[];
    for (final s in listening) {
      final trimmed = s.assistantName.trim();
      if (trimmed.isNotEmpty && !names.contains(trimmed)) names.add(trimmed);
    }
    final singleName = names.length == 1 ? names.single : null;
    final cleanFallback = fallbackName.trim().isNotEmpty ? fallbackName.trim() : defaultAssistantName;
    final title = singleName ?? cleanFallback;
    final text = !wakeMode
        ? l10n.listeningNotificationActive
        : singleName != null
            ? l10n.listeningNotificationWake(singleName)
            : l10n.listeningNotificationWakeMulti;

    return ListeningNotificationState(
      title: title,
      text: text,
      muteLabel: l10n.listeningNotificationMute,
      wakeMode: wakeMode,
    );
  }

  Map<String, Object?> toMap() => {
        'title': title,
        'text': text,
        'muteLabel': muteLabel,
        'wakeMode': wakeMode,
      };

  @override
  bool operator ==(Object other) =>
      other is ListeningNotificationState &&
      other.title == title &&
      other.text == text &&
      other.muteLabel == muteLabel &&
      other.wakeMode == wakeMode;

  @override
  int get hashCode => Object.hash(title, text, muteLabel, wakeMode);

  @override
  String toString() =>
      'ListeningNotificationState(title: $title, text: $text, muteLabel: $muteLabel, wakeMode: $wakeMode)';
}

/// Synchronizes Android's persistent silent listening notification (`minerva/listening_notification`,
/// backed by `LinkService.kt`) with the active listening state of Minerva's remote sessions.
class ListeningNotificationController {
  ListeningNotificationController({
    MethodChannel? channel,
    bool? enabled,
    AppLocalizations Function()? l10nProvider,
    String Function()? fallbackNameProvider,
  })  : _channel = channel ?? const MethodChannel('minerva/listening_notification'),
        _enabled = enabled ?? (!kIsWeb && Platform.isAndroid),
        _l10nProvider = l10nProvider ?? (() => strings),
        _fallbackNameProvider = fallbackNameProvider ?? (() => assistantNameSetting.value);

  final MethodChannel _channel;
  final bool _enabled;
  final AppLocalizations Function() _l10nProvider;
  final String Function() _fallbackNameProvider;

  ListeningNotificationState? _lastSent;
  bool _hasSynced = false;
  bool _disposed = false;
  VoidCallback? _onMuteRequested;

  /// Last state sent to native Android (`null` when hidden or not yet shown).
  ListeningNotificationState? get current => _lastSent;

  /// Registers a callback invoked when the user taps the notification's Mute quick action.
  void setOnMuteRequested(VoidCallback? callback) {
    _onMuteRequested = callback;
    if (!_enabled) return;
    if (callback == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'mute' && !_disposed) {
        // Native LinkService already tore down the notification before notifying Dart; reset our
        // cached state so any subsequent unmute or sync always pushes the truthful state.
        _lastSent = null;
        _hasSynced = false;
        _onMuteRequested?.call();
      }
    });
  }

  /// Recomputes and pushes the persistent notification state to native Android when it changes.
  Future<void> sync({
    required bool audioRunning,
    required Iterable<ListeningSessionSnapshot> sessions,
  }) async {
    if (!_enabled || _disposed) return;
    final next = ListeningNotificationState.resolve(
      audioRunning: audioRunning,
      sessions: sessions,
      l10n: _l10nProvider(),
      fallbackName: _fallbackNameProvider(),
    );
    if (_hasSynced && next == _lastSent) return;
    _hasSynced = true;
    _lastSent = next;
    await _push(next);
  }

  /// Immediately hides the persistent notification.
  Future<void> hide() async {
    if (!_enabled || _disposed) return;
    if (_hasSynced && _lastSent == null) return;
    _hasSynced = true;
    _lastSent = null;
    await _push(null);
  }

  Future<void> _push(ListeningNotificationState? state) async {
    try {
      if (state == null) {
        await _channel.invokeMethod<void>('hide');
      } else {
        await _channel.invokeMethod<void>('show', state.toMap());
      }
    } on MissingPluginException {
      // Not running on Android or no native handler registered in tests.
    } on PlatformException catch (e) {
      debugPrint('listening notification sync failed: $e');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _onMuteRequested = null;
    if (!_enabled) return;
    _channel.setMethodCallHandler(null);
    if (_lastSent != null) {
      _lastSent = null;
      unawaited(_push(null));
    }
  }
}
