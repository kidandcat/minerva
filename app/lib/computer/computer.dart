import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'user_activity_guard.dart';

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

/// The accessibility tree of one window, from [Computer.tree].
class AxTree {
  AxTree({required this.text, required this.count, required this.app, required this.pid});

  factory AxTree.fromMap(Map<Object?, Object?> m) => AxTree(
        text: m['text'] as String? ?? '',
        count: (m['count'] as num?)?.toInt() ?? 0,
        app: m['app'] as String? ?? '',
        pid: (m['pid'] as num?)?.toInt() ?? 0,
      );

  /// One element per line, one space of indentation per level: ` [12] field "To" = "ana@x.com"`.
  final String text;
  final int count;
  final String app;
  final int pid;

  late final Map<int, String> _lines = {
    for (final m in RegExp(r'^\s*\[(\d+)\] (.*)$', multiLine: true).allMatches(text))
      int.parse(m.group(1)!): m.group(2)!,
  };

  /// The line of element [index] without the index, e.g. `button "Send"`.
  String? line(int index) => _lines[index];
}

/// The element under a screen point, from [Computer.elementAt].
typedef HitElement = ({String line, String app, int pid});

/// Dart side of the `minerva/computer` method channel (macos/Runner/ComputerControl.swift).
///
/// Coordinates are global screen points. Errors arrive as [PlatformException] with codes such as
/// `no_accessibility`, `no_screen`, `bad_index`, `gone`, `bad_args`, `not_found`, `busy` (the user
/// is typing: try again in a few seconds), or `user_active` (real human input occurred mid-action).
///
/// Input goes to the target app in the background by default: the real pointer stays put and the
/// user's app keeps the front and the keyboard. [visible] moves the real pointer and brings the app
/// to the front instead (design §3.5 "Background input"). [windowId] (the captured window of a
/// screenshot) picks the window a screen point belongs to when another one covers it.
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

  /// Starts the native human input activity monitor. Returns `null` when unavailable on this platform.
  Future<UserActivitySnapshot?> startActivityMonitor() async {
    try {
      final m = await _call<Map>('startActivityMonitor');
      if (m == null) return null;
      return UserActivitySnapshot.fromMap(m);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      if (e.code == 'not_implemented' || e.code == 'unsupported') return null;
      rethrow;
    } on FlutterError {
      return null;
    }
  }

  /// Stops the native human input activity monitor (no-op when unavailable).
  Future<void> stopActivityMonitor() async {
    try {
      await _call<void>('stopActivityMonitor');
    } on MissingPluginException {
      // Unsupported platform.
    } on PlatformException catch (e) {
      if (e.code != 'not_implemented' && e.code != 'unsupported') rethrow;
    } on FlutterError {
      // Pure Dart test without initialized binding.
    }
  }

  /// Queries real human input activity since [sinceSeq]. Returns `null` when unavailable.
  Future<UserActivitySnapshot?> userActivity({int? sinceSeq}) async {
    try {
      final m = await _call<Map>('userActivity', {'sinceSeq': sinceSeq});
      if (m == null) return null;
      return UserActivitySnapshot.fromMap(m);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      if (e.code == 'not_implemented' || e.code == 'unsupported') return null;
      rethrow;
    } on FlutterError {
      return null;
    }
  }

  /// The main display, or window [windowId]; only [region] of it (screen points: x, y, w, h),
  /// enlarged, when given (a zoom).
  Future<Screenshot> screenshot({int? windowId, List<double>? region}) async => Screenshot.fromMap(
      (await _call<Map>('screenshot', {'windowId': windowId, 'region': region}))!,
      windowId: windowId);

  /// Accessibility tree of the focused window of [pid] (the app in front when null), only what
  /// shows inside [region] (screen points: x, y, w, h) when given. Its `[n]` indexes are what
  /// [click], [moveTo] and [type] take until the next tree.
  Future<AxTree> tree({int? pid, int maxNodes = 200, List<double>? region}) async =>
      AxTree.fromMap((await _call<Map>('tree', {'pid': pid, 'maxNodes': maxNodes, 'region': region}))!);

  /// The element under a screen point (in window [windowId] when given), or null.
  Future<HitElement?> elementAt(double x, double y, {int? windowId}) async {
    final m = await _call<Map>('elementAt', {'x': x, 'y': y, 'windowId': windowId});
    if (m == null) return null;
    return (line: m['line'] as String? ?? '', app: m['app'] as String? ?? '', pid: (m['pid'] as num?)?.toInt() ?? 0);
  }

  /// Clicks element [index] of the last [tree] (a plain left click on a button or link presses it
  /// through AX), or the screen point [x],[y], [count] times (1-3) with [button] (left, right,
  /// middle), holding [modifiers] (e.g. `cmd`, `cmd+shift`).
  Future<String> click({
    int? index,
    double? x,
    double? y,
    String button = 'left',
    int count = 1,
    String? modifiers,
    int? windowId,
    bool visible = false,
    int? baselineSeq,
  }) async =>
      await _call<String>('click', {
        'index': index,
        'x': x,
        'y': y,
        'button': button,
        'count': count,
        'modifiers': modifiers,
        'windowId': windowId,
        'visible': _flag(visible),
        'baselineSeq': baselineSeq,
      }) ??
      '';

  /// Hovers the screen point [x],[y] (the real pointer goes there and stays when [visible]).
  Future<String> move(double x, double y, {int? windowId, bool visible = false, int? baselineSeq}) async =>
      await _call<String>(
          'move', {'x': x, 'y': y, 'windowId': windowId, 'visible': _flag(visible), 'baselineSeq': baselineSeq}) ??
      '';

  /// Hovers element [index] of the last [tree] (the real pointer goes there and stays when [visible]).
  Future<String> moveTo(int index, {bool visible = false, int? baselineSeq}) async =>
      await _call<String>('move', {'index': index, 'visible': _flag(visible), 'baselineSeq': baselineSeq}) ?? '';

  /// Drags with the left button from [x],[y] to [toX],[toY], holding [modifiers]. Always visible.
  Future<String> drag({
    required double x,
    required double y,
    required double toX,
    required double toY,
    String? modifiers,
    int? baselineSeq,
  }) async =>
      await _call<String>('drag', {
        'x': x,
        'y': y,
        'toX': toX,
        'toY': toY,
        'modifiers': modifiers,
        'baselineSeq': baselineSeq,
      }) ??
      '';

  /// Types [text] at the keyboard focus (newlines press Return), focusing element [index] of the
  /// last [tree] first.
  Future<String> type(String text, {int? index, bool visible = false, int? baselineSeq}) async =>
      await _call<String>(
          'type', {'text': text, 'index': index, 'visible': _flag(visible), 'baselineSeq': baselineSeq}) ??
      '';

  /// Presses a key combo such as `cmd+t`, `return`, `cmd+shift+4`, [repeat] times.
  Future<String> key(String combo, {int repeat = 1, bool visible = false, int? baselineSeq}) async =>
      await _call<String>('key', {
        'combo': combo,
        'repeat': repeat == 1 ? null : repeat,
        'visible': _flag(visible),
        'baselineSeq': baselineSeq,
      }) ??
      '';

  /// Scrolls by lines (dy > 0 down, dx > 0 right), at screen point [x],[y] when given, holding
  /// [modifiers].
  Future<String> scroll({
    int dx = 0,
    int dy = 0,
    double? x,
    double? y,
    String? modifiers,
    int? windowId,
    bool visible = false,
    int? baselineSeq,
  }) async =>
      await _call<String>('scroll', {
        'dx': dx,
        'dy': dy,
        'x': x,
        'y': y,
        'modifiers': modifiers,
        'windowId': windowId,
        'visible': _flag(visible),
        'baselineSeq': baselineSeq,
      }) ??
      '';

  /// Opens an app (name or bundle id), a URL or a file path; behind the user's app unless [visible].
  Future<String> open(String target, {bool visible = false, int? baselineSeq}) async =>
      await _call<String>('open', {'target': target, 'visible': _flag(visible), 'baselineSeq': baselineSeq}) ?? '';

  /// Makes [pid] the app the next actions go to; brings it to the front only when [visible].
  Future<String> activate(int pid, {bool visible = false, int? baselineSeq}) async =>
      await _call<String>('activate', {'pid': pid, 'visible': _flag(visible), 'baselineSeq': baselineSeq}) ?? '';

  /// Sent only when set, so calls in the default background mode carry no flag.
  static bool? _flag(bool visible) => visible ? true : null;
}
