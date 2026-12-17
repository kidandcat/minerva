import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../presence/presence.dart';
import 'remote_multi_view.dart';

/// Dart side of Android's transparent edge-to-edge assistant overlay (`minerva/assist`, see
/// `AssistActivity.kt`, `AssistService.kt` and `MinervaEngine.kt`).
///
/// Receives launch metadata (keyguard flag, screen bounds and exact Android 12+ hardware rounded
/// corner radii), switches [RemoteHome] into the frameless transparent [AssistOverlayScreen] using
/// Minerva's real [PresenceView] shader, expands into full-screen `MainActivity` only on user
/// request or when Minerva sends a live display view (`show`/`html`/`graph`/`form`/`video`), and
/// hides cleanly when Minerva runs `phone_*` control tools so accessibility reads and taps are
/// never obstructed.
class AssistOverlayBridge {
  AssistOverlayBridge({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('minerva/assist');

  final MethodChannel _channel;

  bool _active = false;
  bool _fromKeyguard = false;
  Size _fallbackScreenSize = Size.zero;
  BorderRadius _cornerRadii = BorderRadius.zero;

  /// Whether Android's transparent assistant overlay is currently visible.
  bool get active => _active;

  /// Whether the current overlay session was launched over the Android lock screen.
  bool get fromKeyguard => _fromKeyguard;

  /// Logical phone screen size reported by Android so `hello` carries accurate bounds.
  Size get fallbackScreenSize => _fallbackScreenSize;

  /// Physical display corner radii in logical dp reported by Android 12+ (`WindowInsets.getRoundedCorner`).
  BorderRadius get cornerRadii => _cornerRadii;

  /// Parses `[topLeft, topRight, bottomRight, bottomLeft]` logical dp radii from native.
  static BorderRadius parseCornerRadii(Object? raw) {
    if (raw is! List || raw.length != 4) return BorderRadius.zero;
    double radiusAt(int i) {
      final v = raw[i];
      if (v is! num || !v.isFinite) return 0;
      return v.toDouble().clamp(0.0, 120.0);
    }

    final tl = radiusAt(0);
    final tr = radiusAt(1);
    final br = radiusAt(2);
    final bl = radiusAt(3);
    if (tl == 0 && tr == 0 && br == 0 && bl == 0) return BorderRadius.zero;
    return BorderRadius.only(
      topLeft: Radius.circular(tl),
      topRight: Radius.circular(tr),
      bottomRight: Radius.circular(br),
      bottomLeft: Radius.circular(bl),
    );
  }

  /// Picks the most salient paired host for the assistant overlay:
  /// speaking -> thinking -> first ready unmuted -> first ready -> first configured.
  static RemoteHostSession? selectPrimarySession(List<RemoteHostSession> sessions) {
    if (sessions.isEmpty) return null;
    return sessions.where((s) => s.assistant.isSpeaking).firstOrNull ??
        sessions.where((s) => s.assistant.ready && s.assistant.presence.mode == PresenceMode.thinking).firstOrNull ??
        sessions.where((s) => s.assistant.ready && !s.assistant.micMuted && !s.assistant.muted).firstOrNull ??
        sessions.where((s) => s.assistant.ready).firstOrNull ??
        sessions.first;
  }

  /// Reads the launch metadata from native (`initial`), supporting both the structured map
  /// returned by `MinervaEngine` and legacy boolean responses in tests.
  Future<({bool assist, bool overlayActive, bool fromKeyguard, Size screenSize, BorderRadius cornerRadii})>
      readInitial() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('initial');
      if (raw is bool) {
        return (
          assist: raw,
          overlayActive: false,
          fromKeyguard: false,
          screenSize: Size.zero,
          cornerRadii: BorderRadius.zero,
        );
      }
      if (raw is Map) {
        final w = (raw['screenWidth'] as num?)?.toDouble() ?? 0;
        final h = (raw['screenHeight'] as num?)?.toDouble() ?? 0;
        final size = w > 0 && h > 0 ? Size(w, h) : Size.zero;
        final overlay = raw['overlayActive'] == true;
        final keyguard = raw['fromKeyguard'] == true;
        final corners = parseCornerRadii(raw['cornerRadii']);
        if (size != Size.zero) _fallbackScreenSize = size;
        if (corners != BorderRadius.zero) _cornerRadii = corners;
        _active = overlay;
        _fromKeyguard = overlay && keyguard;
        return (
          assist: raw['assist'] == true,
          overlayActive: overlay,
          fromKeyguard: keyguard,
          screenSize: size,
          cornerRadii: corners,
        );
      }
    } on MissingPluginException {
      // Not on Android.
    }
    return (
      assist: false,
      overlayActive: false,
      fromKeyguard: false,
      screenSize: Size.zero,
      cornerRadii: BorderRadius.zero,
    );
  }

  /// Installs the native-to-Dart handler for `minerva/assist` events.
  void setHandler({
    required void Function(bool fromKeyguard, Size screenSize, BorderRadius cornerRadii) onShow,
    required void Function(BorderRadius cornerRadii) onCornersChanged,
    required void Function(bool suspend) onHide,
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
          final corners = parseCornerRadii(args['cornerRadii']);
          if (size != Size.zero) _fallbackScreenSize = size;
          if (corners != BorderRadius.zero) _cornerRadii = corners;
          _active = true;
          _fromKeyguard = fromKeyguard;
          onShow(fromKeyguard, size, _cornerRadii);
        case 'assist_corners':
          final corners = parseCornerRadii(args['cornerRadii']);
          if (corners != _cornerRadii) {
            _cornerRadii = corners;
            onCornersChanged(corners);
          }
        case 'assist_hide':
          _active = false;
          _fromKeyguard = false;
          onHide(args['suspend'] == true);
        case 'app_resumed':
          final expanded = args['expand'] == true;
          _active = false;
          _fromKeyguard = false;
          onAppResumed(args['fromAssist'] == true, expanded);
        case 'app_closed':
          onAppClosed();
        case 'assist':
          onLegacyAssist();
      }
    });
  }

  void clearHandler() => _channel.setMethodCallHandler(null);

  /// Dismisses `AssistActivity` cleanly (optionally keeping the voice session alive).
  Future<void> dismiss({bool keepSessionAlive = false}) async {
    _active = false;
    _fromKeyguard = false;
    try {
      await _channel.invokeMethod<void>('dismiss', {'keepSessionAlive': keepSessionAlive});
    } catch (_) {
      // Ignored on non-Android platforms or tests without a native handler.
    }
  }

  /// Opens full-screen `MainActivity` from the transparent overlay.
  Future<void> expand({bool forDisplay = false}) async {
    if (!_active && forDisplay) return;
    _active = false;
    _fromKeyguard = false;
    try {
      await _channel.invokeMethod<void>('expand', {'forDisplay': forDisplay});
    } catch (_) {
      // Ignored on non-Android platforms or tests without a native handler.
    }
  }

  /// Opens full-screen `MainActivity` when Minerva sends a visual view (`show`/`html`/`form`/...)
  /// or needs interactive confirmation while the transparent overlay is active.
  Future<void> expandForDisplay() => expand(forDisplay: true);

  /// Hides the transparent overlay while keeping the voice session alive so `phone_*` accessibility
  /// tools can read and tap the underlying app unobstructed.
  Future<void> hideForPhoneControl() async {
    if (!_active) return;
    _active = false;
    _fromKeyguard = false;
    try {
      await _channel.invokeMethod<void>('hide', {'keepSessionAlive': true});
    } catch (_) {
      // Ignored on non-Android platforms or tests without a native handler.
    }
  }
}
