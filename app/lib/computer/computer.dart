import 'package:flutter/services.dart';

/// A screenshot from [Computer.screenshot].
///
/// Image pixels map to global screen points (origin at the top-left of the main display) as
/// `point = origin + px * scale`.
class Screenshot {
  const Screenshot({
    required this.jpeg,
    required this.width,
    required this.height,
    required this.originX,
    required this.originY,
    required this.scale,
    this.windowId,
  });

  factory Screenshot.fromMap(Map<Object?, Object?> m, {int? windowId}) => Screenshot(
        jpeg: m['jpeg'] as Uint8List,
        width: (m['width'] as num).toInt(),
        height: (m['height'] as num).toInt(),
        originX: (m['originX'] as num).toDouble(),
        originY: (m['originY'] as num).toDouble(),
        scale: (m['scale'] as num).toDouble(),
        windowId: windowId,
      );

  final Uint8List jpeg;
  final int width;
  final int height;
  final double originX;
  final double originY;

  /// Screen points per image pixel.
  final double scale;

  /// The captured window, or null for the whole main display.
  final int? windowId;

  bool contains(num x, num y) => x >= 0 && y >= 0 && x <= width && y <= height;

  /// Image pixel -> screen point.
  ({double x, double y}) toScreen(num x, num y) => (x: originX + x * scale, y: originY + y * scale);
}

/// The element under a screen point, from [Computer.elementAt].
typedef HitElement = ({String line, String app, int pid});

/// Dart side of the `minerva/computer` method channel (macos/Runner/ComputerControl.swift).
///
/// Coordinates are global screen points. Errors arrive as [PlatformException] with codes such as
/// `no_accessibility`, `no_screen`, `bad_args`, `not_found`.
class Computer {
  Computer({MethodChannel? channel}) : _channel = channel ?? const MethodChannel(channelName);

  static const channelName = 'minerva/computer';

  final MethodChannel _channel;

  Future<T?> _call<T>(String method, [Map<String, Object?>? args]) => _channel.invokeMethod<T>(
        method,
        args == null ? null : (Map<String, Object?>.of(args)..removeWhere((_, v) => v == null)),
      );

  Future<({bool accessibility, bool screen})> permissions() async => _perms(await _call<Map>('permissions'));

  /// Shows the system prompts for missing permissions and returns the current state.
  Future<({bool accessibility, bool screen})> requestPermissions() async =>
      _perms(await _call<Map>('requestPermissions'));

  static ({bool accessibility, bool screen}) _perms(Map? m) =>
      (accessibility: m?['accessibility'] == true, screen: m?['screen'] == true);

  /// Running regular apps: `{name, pid, bundleId, active}`.
  Future<List<Map<String, Object?>>> apps() async => _list(await _call<List>('apps'));

  /// On-screen app windows, front to back: `{id, pid, app, title, x, y, w, h}` (points).
  Future<List<Map<String, Object?>>> windows() async => _list(await _call<List>('windows'));

  static List<Map<String, Object?>> _list(List? l) =>
      [for (final e in l ?? const []) Map<String, Object?>.from(e as Map)];

  /// The main display, or window [windowId]; only [region] of it (screen points: x, y, w, h),
  /// enlarged, when given (a zoom).
  Future<Screenshot> screenshot({int? windowId, List<double>? region}) async => Screenshot.fromMap(
      (await _call<Map>('screenshot', {'windowId': windowId, 'region': region}))!,
      windowId: windowId);

  /// The element under a screen point, or null.
  Future<HitElement?> elementAt(double x, double y) async {
    final m = await _call<Map>('elementAt', {'x': x, 'y': y});
    if (m == null) return null;
    return (line: m['line'] as String? ?? '', app: m['app'] as String? ?? '', pid: (m['pid'] as num?)?.toInt() ?? 0);
  }

  /// Clicks the screen point [x],[y] [count] times (1-3) with [button] (left, right, middle),
  /// holding [modifiers] (e.g. `cmd`, `cmd+shift`).
  Future<String> click({
    required double x,
    required double y,
    String button = 'left',
    int count = 1,
    String? modifiers,
  }) async =>
      await _call<String>(
          'click', {'x': x, 'y': y, 'button': button, 'count': count, 'modifiers': modifiers}) ??
      '';

  /// Moves the pointer to the screen point [x],[y] and leaves it there.
  Future<String> move(double x, double y) async => await _call<String>('move', {'x': x, 'y': y}) ?? '';

  /// Drags with the left button from [x],[y] to [toX],[toY], holding [modifiers].
  Future<String> drag({
    required double x,
    required double y,
    required double toX,
    required double toY,
    String? modifiers,
  }) async =>
      await _call<String>('drag', {'x': x, 'y': y, 'toX': toX, 'toY': toY, 'modifiers': modifiers}) ?? '';

  /// Types [text] at the keyboard focus (newlines press Return).
  Future<String> type(String text) async => await _call<String>('type', {'text': text}) ?? '';

  /// Presses a key combo such as `cmd+t`, `return`, `cmd+shift+4`, [repeat] times.
  Future<String> key(String combo, {int repeat = 1}) async =>
      await _call<String>('key', {'combo': combo, 'repeat': repeat == 1 ? null : repeat}) ?? '';

  /// Scrolls by lines (dy > 0 down, dx > 0 right), at screen point [x],[y] when given, holding
  /// [modifiers].
  Future<String> scroll({int dx = 0, int dy = 0, double? x, double? y, String? modifiers}) async =>
      await _call<String>('scroll', {'dx': dx, 'dy': dy, 'x': x, 'y': y, 'modifiers': modifiers}) ?? '';

  /// Opens an app (name or bundle id), a URL or a file path.
  Future<String> open(String target) async => await _call<String>('open', {'target': target}) ?? '';

  /// Brings the app [pid] to the front.
  Future<String> activate(int pid) async => await _call<String>('activate', {'pid': pid}) ?? '';
}
