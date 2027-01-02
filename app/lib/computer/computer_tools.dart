import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../mcp/display_mcp_server.dart';
import '../tools/tool_provider.dart';
import '../vault/vault.dart';
import 'computer.dart';
import 'user_activity_guard.dart';

/// Computer use: read a window's accessibility tree (ui_tree, `[n]` per element), see the screen
/// (after a wait), zoom into part of it, click (also double, triple, right, middle, with
/// modifiers, a drag, or just a hover), type, press keys, scroll, open apps and bring them to the
/// front (design §3.5). They are the computer-use workers' alone (lib/workers/workers.dart), not
/// the conversation brain's.
///
/// An element is targeted by its `index` in the last `ui_tree` (exact, and a plain click on a
/// button or link presses it through AX) or by pixels. Coordinates the model passes (x, y) are
/// pixels of the LAST `screen` image; they are converted to screen points here, so the model
/// never deals with scale or origin. A `zoom` image is only for reading: x,y stay pixels of the
/// last `screen`.
///
/// Actions take `screenshot: true` to return a fresh screenshot after them (it becomes the last
/// `screen`), which saves the model the round trip of calling `screen` next; off by default,
/// since every image costs ~900 tokens and stays in the agent's context until it is compacted.
///
/// Actions go to the target app in the background (design §3.5 "Background input"): the real
/// pointer stays where the user has it and their app keeps the front and the keyboard, so an app
/// covered by others is still usable (x,y then come from `screen window_id`). `visible: true`
/// moves the real pointer and brings the app to the front instead, for a user who wants to watch
/// or an app that ignored the background input. Drags are always visible.
///
/// When the user interacts with the Mac (mouse movement, click, scroll or typing), [ComputerTools]
/// yields automatically until they stay idle (~2.8 s) and re-observes the updated `screen` and/or
/// `ui_tree` before letting stale actions run.
///
/// Every action runs at once; nothing is confirmed by the user (design §3.5).
class ComputerTools extends ToolProvider {
  ComputerTools({
    Computer? computer,
    this.settle = const Duration(milliseconds: 150),
    this.interStep = const Duration(milliseconds: 80),
    this.look = const Duration(milliseconds: 700),
    this.vault,
    UserActivitySource? activitySource,
    Duration idleThreshold = UserActivityGuard.defaultIdleThreshold,
    Duration activityPollInterval = UserActivityGuard.defaultPollInterval,
    Duration maxYieldWait = UserActivityGuard.defaultMaxWait,
    void Function(bool yielding, List<String> kinds)? onYieldChange,
    @visibleForTesting DateTime Function()? now,
    @visibleForTesting Future<void> Function(Duration)? wait,
  }) : computer = computer ?? Computer() {
    _guard = UserActivityGuard(
      source: activitySource ?? ComputerUserActivitySource(this.computer),
      idleThreshold: idleThreshold,
      pollInterval: activityPollInterval,
      maxWait: maxYieldWait,
      onYieldChange: onYieldChange,
      now: now,
      wait: wait,
    );
  }

  final Computer computer;
  late final UserActivityGuard _guard;

  /// Fills `{{vault:name.field}}` placeholders in type_text (design §3.9).
  final Vault? vault;

  /// Wait after an action so the UI reacts before the model looks again.
  final Duration settle;

  /// Short pause between consecutive steps inside `batch`.
  final Duration interStep;

  /// Wait after an action before its `screenshot: true` is taken (instead of [settle]): enough
  /// for menus, animations and most in-app changes; for slow pages the model calls `screen` with
  /// `wait`.
  final Duration look;

  /// Longest `wait` of `screen`, in seconds.
  static const maxWait = 30;
  static const _maxBatchSteps = 12;
  static const _actionTools = {'click', 'type_text', 'press_key', 'scroll', 'open', 'activate', 'batch', 'zoom'};

  /// Tools that act on (or look at) the whole screen of the Mac: Minerva's window gets out of
  /// the way first (it shrinks to the orb), so it neither covers the apps nor takes their
  /// keyboard. Background actions do not need it (they go to the app's window, not to the
  /// screen), nor `screen` of one window, nor `zoom` (it looks again at what the last `screen`
  /// already showed), nor `ui_tree` (it reads the app, not the pixels). Visible ones do, and so do
  /// those that are visible anyway: drags, right or middle clicks, anything with modifiers.
  static bool needsScreen(String name, Map<String, dynamic> args) => switch (name) {
        'click' => args['visible'] == true ||
            args['to_x'] != null ||
            args['to_y'] != null ||
            _modifiersOf(args) != null ||
            (args['button'] != null && args['button'] != 'left'),
        'scroll' => args['visible'] == true || _modifiersOf(args) != null,
        'type_text' || 'press_key' || 'open' || 'activate' => args['visible'] == true,
        'screen' => args['window_id'] == null,
        'batch' => _batchNeedsScreen(args),
        _ => false,
      };

  static bool _batchNeedsScreen(Map<String, dynamic> args) {
    final steps = args['steps'];
    if (steps is! List) return false;
    for (final raw in steps) {
      if (raw is! Map) continue;
      final action = '${raw['action'] ?? ''}';
      final stepArgs = raw['args'] is Map ? (raw['args'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
      if (action != 'batch' && needsScreen(action, stepArgs)) return true;
    }
    return false;
  }

  Screenshot? _shot;
  AxTree? _tree;
  bool _askedPermissions = false;
  Future<void> _tail = Future<void>.value();
  int _yieldEpoch = 0;

  /// Starts watching human input early (idempotent; no-op when unsupported on this platform).
  Future<void> startActivityMonitor() => _guard.ensureStarted();

  Future<void> dispose() => _guard.dispose();

  static const _index = {'type': 'integer'};
  static const _px = {'type': 'number'};
  static const _look = {'type': 'boolean'};
  static const _treeFlag = {'type': 'boolean'};
  static const _visible = {'type': 'boolean'};

  // Kept short: every byte counts against Antigravity's tool budget (test/mcp/tool_budget_test.dart).
  // Anthropic's separate actions are folded in where it costs no clarity: wait into screen,
  // left_click_drag into click (to_x,to_y), double/triple/right/middle click into click's
  // count and button.
  @override
  final List<McpTool> tools = const [
    McpTool(
      'ui_tree',
      'Visible elements of the front window (or app pid): `[n] role "label" = "value"`. n is the index '
          'for click/type_text until the next ui_tree. region [x0,y0,x1,y1]: only that part of the last '
          'screenshot.',
      {
        'type': 'object',
        'properties': {
          'pid': {'type': 'integer'},
          'region': {
            'type': 'array',
            'items': {'type': 'number'},
          },
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'screen',
      'Screenshot of the main display or window_id (from windows), after wait seconds (max 30). x,y '
          'you pass are pixels of the LAST screenshot.',
      {
        'type': 'object',
        'properties': {
          'window_id': {'type': 'integer'},
          'wait': {'type': 'number'},
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'zoom',
      'Region [x0,y0,x1,y1] of the last screenshot at higher resolution, to read small text. x,y stay '
          'its pixels.',
      {
        'type': 'object',
        'properties': {
          'region': {
            'type': 'array',
            'items': {'type': 'number'},
          },
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool('apps', 'Running apps: name, pid, bundle id, which is active.', {'type': 'object', 'properties': {}}, annotations: McpToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)),
    McpTool(
      'windows',
      'On-screen app windows, front to back: id, app, pid, title, frame.',
      {'type': 'object', 'properties': {}},
      annotations: McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'click',
      'Click element index (from ui_tree; a real click on it) or pixel x,y; count '
          '2/3: double/triple, 0: only move there (hover); modifiers held (cmd, shift+alt…); to_x,to_y: '
          'drag from x,y there. screenshot: the screen after. Actions run in the background (user\'s '
          'pointer and front app untouched); visible: real pointer, app to front.',
      {
        'type': 'object',
        'properties': {
          'index': _index,
          'x': _px,
          'y': _px,
          'button': {
            'type': 'string',
            'enum': ['left', 'right', 'middle'],
          },
          'count': {'type': 'integer'},
          'modifiers': {'type': 'string'},
          'to_x': _px,
          'to_y': _px,
          'screenshot': _look,
          'tree': _treeFlag,
          'visible': _visible,
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'type_text',
      'Type text at focus or element index. "\\n" presses Return. {{vault:name.field}} supported. '
          'tree/screenshot inspects after.',
      {
        'type': 'object',
        'properties': {
          'text': {'type': 'string'},
          'index': _index,
          'screenshot': _look,
          'tree': _treeFlag,
          'visible': _visible,
        },
        'required': ['text'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'press_key',
      'Press key or combo repeat times (return, tab, delete, cmd+t…). tree/screenshot inspects after.',
      {
        'type': 'object',
        'properties': {
          'combo': {'type': 'string'},
          'repeat': {'type': 'integer'},
          'screenshot': _look,
          'tree': _treeFlag,
          'visible': _visible,
        },
        'required': ['combo'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'scroll',
      'Scroll amount lines (default 5) over x,y. tree/screenshot inspects after.',
      {
        'type': 'object',
        'properties': {
          'direction': {
            'type': 'string',
            'enum': ['up', 'down', 'left', 'right'],
          },
          'amount': {'type': 'integer'},
          'x': _px,
          'y': _px,
          'screenshot': _look,
          'tree': _treeFlag,
          'visible': _visible,
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'open',
      'Open an app, URL or file behind the user\'s app unless visible. tree/screenshot inspects after.',
      {
        'type': 'object',
        'properties': {
          'target': {'type': 'string'},
          'tree': _treeFlag,
          'screenshot': _look,
          'visible': _visible,
        },
        'required': ['target'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'activate',
      'Work in a running app (pid or app name). visible: bring to front. tree/screenshot inspects after.',
      {
        'type': 'object',
        'properties': {
          'pid': {'type': 'integer'},
          'app': {'type': 'string'},
          'tree': _treeFlag,
          'screenshot': _look,
          'visible': _visible,
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'batch',
      'Run Mac actions in order (stops on error): click, type_text, press_key, scroll, open, activate, wait. '
          'Set tree or screenshot true to inspect once at the end.',
      {
        'type': 'object',
        'properties': {
          'steps': {
            'type': 'array',
            'items': {
              'type': 'object',
              'properties': {
                'action': {
                  'type': 'string',
                  'enum': ['click', 'type_text', 'press_key', 'scroll', 'open', 'activate', 'wait'],
                },
                'args': {'type': 'object'},
              },
              'required': ['action'],
            },
          },
          'tree': _treeFlag,
          'screenshot': _look,
        },
        'required': ['steps'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
  ];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name == 'apps') return _runSafe(name, _apps);
    if (name == 'windows') return _runSafe(name, _windows);

    final entryEpoch = _yieldEpoch;
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;

    await previous;
    try {
      if (_yieldEpoch != entryEpoch && _actionTools.contains(name)) {
        return const ToolResult(
          'Skipped because an earlier action paused for user activity; review the updated screen before continuing.',
          yielded: true,
        );
      }
      return await _runSafe(name, () => _dispatch(name, args));
    } finally {
      done.complete();
    }
  }

  Future<ToolResult> _runSafe(String name, Future<ToolResult> Function() fn) async {
    try {
      return await fn();
    } on MissingPluginException {
      return ToolResult.error('error: desktop computer use ($name) is not available on this platform yet');
    } on PlatformException catch (e) {
      return _platformError(e);
    } on _ArgError catch (e) {
      return ToolResult.error(e.message);
    }
  }

  Future<ToolResult> _dispatch(String name, Map<String, dynamic> args) async {
    switch (name) {
      case 'ui_tree':
        return _uiTree(args);
      case 'screen':
        return _screen(args);
      case 'zoom':
        return _guardedZoom(args);
      case 'click':
        final drag = args['to_x'] != null || args['to_y'] != null;
        return _runGuardedAction(
          name,
          args,
          (baseline) => drag ? _drag(args, baselineSeq: baseline) : _click(args, baselineSeq: baseline),
        );
      case 'type_text':
        return _runGuardedAction(name, args, (baseline) => _type(args, baselineSeq: baseline));
      case 'press_key':
        return _runGuardedAction(name, args, (baseline) => _key(args, baselineSeq: baseline));
      case 'scroll':
        return _runGuardedAction(name, args, (baseline) => _scroll(args, baselineSeq: baseline));
      case 'open':
        return _runGuardedAction(name, args, (baseline) => _open(args, baselineSeq: baseline));
      case 'activate':
        return _runGuardedAction(name, args, (baseline) => _activate(args, baselineSeq: baseline));
      case 'batch':
        return _batch(args);
    }
    return ToolResult.error('unknown tool $name');
  }

  Future<ToolResult> _runGuardedAction(
    String name,
    Map<String, dynamic> args,
    Future<String> Function(int? baselineSeq) body,
  ) async {
    final gate = await _guard.beforeAction();
    final early = _earlyStop(gate);
    if (early != null) return early;
    if (gate.decision == YieldDecision.reobserve) {
      return _reobserveAfterUserActivity(actionName: name, kinds: gate.kinds, midAction: false);
    }
    final String resultText;
    try {
      resultText = await body(gate.baselineSeq);
    } on PlatformException catch (e) {
      if (e.code != 'user_active') rethrow;
      final after = await _guard.afterMidActionInterruption();
      final stop = _earlyStop(after);
      if (stop != null) return stop;
      return _reobserveAfterUserActivity(actionName: name, kinds: after.kinds, midAction: true);
    }
    return _after(args, resultText);
  }

  Future<ToolResult> _guardedZoom(Map<String, dynamic> args) async {
    final gate = await _guard.beforeAction();
    final early = _earlyStop(gate);
    if (early != null) return early;
    if (gate.decision == YieldDecision.reobserve) {
      return _reobserveAfterUserActivity(actionName: 'zoom', kinds: gate.kinds, midAction: false);
    }
    return _zoom(args);
  }

  ToolResult? _earlyStop(YieldOutcome outcome) => switch (outcome.decision) {
        YieldDecision.timedOut => const ToolResult.error(
            'error: timed out waiting for the user to stop interacting with the screen',
          ),
        YieldDecision.cancelled => const ToolResult.error('cancelled'),
        _ => null,
      };

  static String _observationNote(YieldOutcome outcome) {
    if (!outcome.userInteracted && !outcome.waited) return '';
    final what = UserActivityGuard.describeKinds(outcome.kinds);
    return 'Note: the user interacted with the screen ($what) and paused; this shows the latest state after their changes.\n';
  }

  Future<ToolResult> _platformError(PlatformException e) async {
    if (e.code == 'no_accessibility' || e.code == 'no_screen') {
      if (!_askedPermissions) {
        _askedPermissions = true;
        try {
          await computer.requestPermissions();
        } on PlatformException {
          // The error below is what matters.
        }
      }
      return ToolResult.error('${e.message}. Ask the user to grant it in System Settings, then retry.');
    }
    return ToolResult.error(e.message ?? e.code);
  }

  // Looking.

  Future<ToolResult> _uiTree(Map<String, dynamic> args) async {
    final obs = await _guard.beforeObservation();
    final early = _earlyStop(obs);
    if (early != null) return early;
    final before = await _guard.snapshot();
    final tree = await computer.tree(pid: _int(args['pid']), region: _region(args['region']));
    _tree = tree;
    _guard.markObserved(before?.seq);
    final hint = tree.count < 5 ? '\n(few accessible elements: use screen and click by pixels)' : '';
    return ToolResult('${_observationNote(obs)}${tree.text}$hint');
  }

  Future<ToolResult> _screen(Map<String, dynamic> args) async {
    final wait = args['wait'] is num ? (args['wait'] as num).clamp(0, maxWait) : 0;
    if (wait > 0) await Future<void>.delayed(Duration(milliseconds: (wait * 1000).round()));
    final obs = await _guard.beforeObservation();
    final early = _earlyStop(obs);
    if (early != null) return early;
    final windowId = _int(args['window_id']);
    final before = await _guard.snapshot();
    final shot = await computer.screenshot(windowId: windowId);
    _guard.markObserved(before?.seq);
    final waited = wait > 0 ? 'waited ${wait}s\n' : '';
    return _shoot(shot, before: '$waited${_observationNote(obs)}');
  }

  /// [shot] becomes the last screenshot: the pixels of the next x,y.
  ToolResult _shoot(Screenshot shot, {String before = ''}) {
    _shot = shot;
    final what = shot.windowId == null ? 'main display' : 'window ${shot.windowId}';
    return ToolResult(
      '${before}Screenshot of the $what, ${shot.width}×${shot.height} px. Pass x,y in these pixels.',
      jpeg: shot.jpeg,
    );
  }

  /// The action's result [text], with a fresh screenshot or updated `ui_tree` when requested.
  Future<ToolResult> _after(Map<String, dynamic> args, String text) async {
    if (args['screenshot'] == true) {
      await Future<void>.delayed(look);
      final obs = await _guard.beforeObservation();
      final early = _earlyStop(obs);
      if (early != null) return early;
      final before = await _guard.snapshot();
      final shot = await _again();
      _guard.markObserved(before?.seq);
      return _shoot(shot, before: '$text\n${_observationNote(obs)}');
    }
    await Future<void>.delayed(settle);
    if (args['tree'] == true) {
      try {
        final obs = await _guard.beforeObservation();
        final early = _earlyStop(obs);
        if (early != null) return early;
        final before = await _guard.snapshot();
        final tree = await computer.tree();
        _tree = tree;
        _guard.markObserved(before?.seq);
        final hint = tree.count < 5 ? '\n(few accessible elements: use screen and click by pixels)' : '';
        return ToolResult('$text\n${_observationNote(obs)}${tree.text}$hint');
      } on PlatformException {
        // Return the action's result even if the window closed before reading the tree.
      }
    }
    return ToolResult(text);
  }

  Future<ToolResult> _reobserveAfterUserActivity({
    required String actionName,
    required List<String> kinds,
    required bool midAction,
    String completedStepsLog = '',
  }) async {
    _yieldEpoch++;
    final before = await _guard.snapshot();
    final hadTree = _tree != null;
    final hadShot = _shot != null;

    AxTree? freshTree;
    Screenshot? freshShot;
    if (hadTree) {
      try {
        freshTree = await computer.tree();
        _tree = freshTree;
      } on PlatformException {
        // Fall through to screenshot below.
      } on MissingPluginException {
        // Ignore on unsupported platforms.
      } on FlutterError {
        // Ignore in pure Dart tests.
      }
    }
    if (hadShot || !hadTree || freshTree == null || freshTree.count < 5) {
      try {
        freshShot = await _again();
        _shot = freshShot;
      } on PlatformException {
        // Return note with whatever state we managed to capture.
      } on MissingPluginException {
        // Ignore on unsupported platforms.
      } on FlutterError {
        // Ignore in pure Dart tests.
      }
    }
    _guard.markObserved(before?.seq);

    final what = UserActivityGuard.describeKinds(kinds);
    final parts = <String>[];
    if (completedStepsLog.isNotEmpty) {
      if (midAction) {
        parts.add(
          'Paused batch because the user interacted with the screen ($what) while running "$actionName". '
          'Resumed after idle. Earlier steps completed:\n$completedStepsLog\n'
          'Remaining steps were stopped; do not assume "$actionName" completed. Review the updated state before continuing.',
        );
      } else {
        parts.add(
          'Paused batch because the user interacted with the screen ($what) before "$actionName". '
          'Resumed after idle. Earlier steps completed:\n$completedStepsLog\n'
          'Remaining steps (starting with "$actionName") were NOT executed. Review the updated state before continuing.',
        );
      }
    } else if (midAction) {
      parts.add(
        'Paused because the user interacted with the screen ($what) while running "$actionName". '
        'Resumed after idle. Do not assume "$actionName" completed; review the updated state before continuing.',
      );
    } else {
      parts.add(
        'Paused because the user interacted with the screen ($what). Resumed after idle. '
        '"$actionName" was NOT executed so Minerva would not act on stale coordinates or state. '
        'Review the updated state before continuing.',
      );
    }

    if (freshTree != null) {
      final hint = freshTree.count < 5 ? '\n(few accessible elements: use screen and click by pixels)' : '';
      parts.add('${freshTree.text}$hint');
    }
    if (freshShot != null) {
      final where = freshShot.windowId == null ? 'main display' : 'window ${freshShot.windowId}';
      parts.add('Screenshot of the $where, ${freshShot.width}×${freshShot.height} px. Pass x,y in these pixels.');
    }

    return ToolResult(parts.join('\n'), jpeg: freshShot?.jpeg, yielded: true);
  }

  Future<ToolResult> _batch(Map<String, dynamic> args) async {
    final steps = args['steps'];
    if (steps is! List || steps.isEmpty) throw const _ArgError('steps must be a non-empty list.');
    if (steps.length > _maxBatchSteps) {
      throw const _ArgError('batch accepts at most $_maxBatchSteps steps.');
    }
    final log = <String>[];
    for (var i = 0; i < steps.length; i++) {
      final raw = steps[i];
      if (raw is! Map) throw _ArgError('step ${i + 1} must be an object.');
      final action = '${raw['action'] ?? ''}'.trim();
      final stepArgs = raw['args'] is Map ? (raw['args'] as Map).cast<String, dynamic>() : <String, dynamic>{};
      if (action == 'wait') {
        final sec = stepArgs['seconds'] is num ? (stepArgs['seconds'] as num).clamp(0, 10) : 0.5;
        await Future<void>.delayed(Duration(milliseconds: (sec * 1000).round()));
        log.add('waited ${sec}s');
        continue;
      }

      final gate = await _guard.beforeAction();
      final early = _earlyStop(gate);
      if (early != null) {
        final done = log.isEmpty ? '' : '${log.join('\n')}\n';
        return ToolResult.error('${done}step ${i + 1} ($action) failed: ${early.text}');
      }
      if (gate.decision == YieldDecision.reobserve) {
        return _reobserveAfterUserActivity(
          actionName: action,
          kinds: gate.kinds,
          midAction: false,
          completedStepsLog: log.join('\n'),
        );
      }

      try {
        final String line;
        switch (action) {
          case 'click':
            final drag = stepArgs['to_x'] != null || stepArgs['to_y'] != null;
            line = await (drag
                ? _drag(stepArgs, baselineSeq: gate.baselineSeq)
                : _click(stepArgs, baselineSeq: gate.baselineSeq));
          case 'type_text':
            line = await _type(stepArgs, baselineSeq: gate.baselineSeq);
          case 'press_key':
            line = await _key(stepArgs, baselineSeq: gate.baselineSeq);
          case 'scroll':
            line = await _scroll(stepArgs, baselineSeq: gate.baselineSeq);
          case 'open':
            line = await _open(stepArgs, baselineSeq: gate.baselineSeq);
          case 'activate':
            line = await _activate(stepArgs, baselineSeq: gate.baselineSeq);
          default:
            throw _ArgError('unsupported batch action "$action".');
        }
        log.add(line);
        if (i < steps.length - 1 && interStep > Duration.zero) {
          await Future<void>.delayed(interStep);
        }
      } on PlatformException catch (e) {
        if (e.code == 'user_active') {
          final after = await _guard.afterMidActionInterruption();
          final stop = _earlyStop(after);
          if (stop != null) {
            final done = log.isEmpty ? '' : '${log.join('\n')}\n';
            return ToolResult.error('${done}step ${i + 1} ($action) failed: ${stop.text}');
          }
          return _reobserveAfterUserActivity(
            actionName: action,
            kinds: after.kinds,
            midAction: true,
            completedStepsLog: log.join('\n'),
          );
        }
        final err = await _platformError(e);
        final done = log.isEmpty ? '' : '${log.join('\n')}\n';
        return ToolResult.error('${done}step ${i + 1} ($action) failed: ${err.text}');
      } on _ArgError catch (e) {
        final done = log.isEmpty ? '' : '${log.join('\n')}\n';
        return ToolResult.error('${done}step ${i + 1} ($action) failed: ${e.message}');
      }
    }
    return _after(args, log.join('\n'));
  }

  Future<Screenshot> _again() async {
    final windowId = _shot?.windowId;
    if (windowId != null) {
      try {
        return await computer.screenshot(windowId: windowId);
      } on PlatformException catch (e) {
        if (e.code != 'not_found') rethrow; // The window closed: the whole display then.
      }
    }
    return computer.screenshot();
  }

  Future<ToolResult> _zoom(Map<String, dynamic> args) async {
    final region = args['region'];
    if (region is! List || region.length != 4 || region.any((v) => v is! num)) {
      throw const _ArgError('region is [x0, y0, x1, y1] in pixels of the last screen image.');
    }
    final shot = _shot;
    if (shot == null) throw const _ArgError('region is in pixels of the last screen image: call screen first.');
    final [x0, y0, x1, y1] = region.cast<num>();
    if (x1 <= x0 || y1 <= y0) throw const _ArgError('region needs x1 > x0 and y1 > y0.');
    if (!shot.contains(x0, y0) || !shot.contains(x1, y1)) {
      throw _ArgError('region outside the last screen image (${shot.width}×${shot.height}).');
    }
    final p = shot.toScreen(x0, y0);
    final zoom = await computer.screenshot(
      windowId: shot.windowId,
      region: [p.x, p.y, (x1 - x0) * shot.scale, (y1 - y0) * shot.scale],
    );
    final times = zoom.width / (x1 - x0);
    return ToolResult(
      'Zoom of ($x0,$y0)-($x1,$y1) of the last screenshot, ${zoom.width}×${zoom.height} px '
      '(${times.toStringAsFixed(1)}× its pixels). Only to look: x,y stay pixels of the last screenshot.',
      jpeg: zoom.jpeg,
    );
  }

  Future<ToolResult> _apps() async {
    final apps = await computer.apps();
    return ToolResult([
      for (final a in apps)
        '${a['name']} pid=${a['pid']} ${a['bundleId']}${a['active'] == true ? ' (active)' : ''}',
    ].join('\n'));
  }

  Future<ToolResult> _windows() async {
    final windows = await computer.windows();
    if (windows.isEmpty) return const ToolResult('no windows on screen');
    return ToolResult([
      for (final w in windows)
        'id=${w['id']} ${w['app']} pid=${w['pid']} "${w['title']}" (${w['x']},${w['y']} ${w['w']}×${w['h']})',
    ].join('\n'));
  }

  // Actions.

  Future<String> _click(Map<String, dynamic> args, {int? baselineSeq}) async {
    final button = switch (args['button']) { 'right' => 'right', 'middle' => 'middle', _ => 'left' };
    final count = (_int(args['count']) ?? 1).clamp(0, 3);
    final visible = args['visible'] == true;
    final index = _element(args);
    if (index != null) {
      return _clickElement(
        index,
        button: button,
        count: count,
        modifiers: _modifiersOf(args),
        visible: visible,
        baselineSeq: baselineSeq,
      );
    }
    final p = _point(args, required: true, names: 'index or x,y')!;
    // A window's screenshot: its pixels go to that window, even when another covers it.
    final windowId = _shot?.windowId;
    if (count == 0) {
      final r = await computer.move(p.x, p.y, windowId: windowId, visible: visible, baselineSeq: baselineSeq);
      final how = r.startsWith('hovered') ? 'hovered' : 'moved the pointer to';
      return '$how image (${p.px},${p.py})${_on(await _hit(p))}';
    }
    final modifiers = _modifiersOf(args);
    // What is under the point names the target in the result, which confirms it.
    final hit = await _hit(p);
    await computer.click(
      x: p.x,
      y: p.y,
      button: button,
      count: count,
      modifiers: modifiers,
      windowId: windowId,
      visible: visible,
      baselineSeq: baselineSeq,
    );
    final how = [
      ?modifiers,
      if (button != 'left') button,
      if (count > 1) const {2: 'double', 3: 'triple'}[count]!,
    ];
    return '${[...how, 'clicked'].join('-')} image (${p.px},${p.py})${_on(hit)}';
  }

  Future<String> _clickElement(
    int index, {
    required String button,
    required int count,
    String? modifiers,
    bool visible = false,
    int? baselineSeq,
  }) async {
    final line = _tree!.line(index);
    if (count == 0) {
      final r = await computer.moveTo(index, visible: visible, baselineSeq: baselineSeq);
      return '${r.startsWith('hovered') ? 'hovered' : 'moved the pointer to'} [$index] $line';
    }
    final r = await computer.click(
      index: index,
      button: button,
      count: count,
      modifiers: modifiers,
      visible: visible,
      baselineSeq: baselineSeq,
    );
    // Pressed through AX (a native button, link… that a click could not reach): native says so.
    if (r.startsWith('pressed')) return r;
    final how = [
      ?modifiers,
      if (button != 'left') button,
      if (count > 1) const {2: 'double', 3: 'triple'}[count]!,
    ];
    // Native adds a line when something else covered the element there (it got the click).
    final newline = r.indexOf('\n');
    final covered = newline < 0 ? '' : ', but ${r.substring(newline + 1)}';
    return '${[...how, 'clicked'].join('-')} [$index] $line$covered';
  }

  Future<String> _drag(Map<String, dynamic> args, {int? baselineSeq}) async {
    if (args['index'] != null) throw const _ArgError('A drag goes from pixel x,y to to_x,to_y: no index.');
    final from = _point(args, required: true)!;
    final to = _point({'x': args['to_x'], 'y': args['to_y']}, required: true, names: 'to_x,to_y')!;
    final modifiers = _modifiersOf(args);
    await computer.drag(x: from.x, y: from.y, toX: to.x, toY: to.y, modifiers: modifiers, baselineSeq: baselineSeq);
    return '${modifiers == null ? '' : '$modifiers-'}dragged image (${from.px},${from.py}) to (${to.px},${to.py})';
  }

  Future<String> _type(Map<String, dynamic> args, {int? baselineSeq}) async {
    final text = args['text'];
    if (text is! String || text.isEmpty) throw const _ArgError('text is required');
    final index = _element(args);
    String typed;
    try {
      typed = vault?.substitute(text) ?? text;
    } on VaultException catch (e) {
      throw _ArgError('error: $e');
    }
    final r = await computer.type(typed, index: index, visible: args['visible'] == true, baselineSeq: baselineSeq);
    // Not even the length of a credential goes back.
    return typed == text ? r : r.replaceFirst(RegExp(r'typed \d+ characters'), 'typed the text with its vault values');
  }

  Future<String> _key(Map<String, dynamic> args, {int? baselineSeq}) async {
    final combo = (args['combo'] as String?)?.trim() ?? '';
    if (combo.isEmpty) throw const _ArgError('combo is required');
    return computer.key(
      combo,
      repeat: (_int(args['repeat']) ?? 1).clamp(1, 50),
      visible: args['visible'] == true,
      baselineSeq: baselineSeq,
    );
  }

  Future<String> _scroll(Map<String, dynamic> args, {int? baselineSeq}) async {
    final amount = (_int(args['amount']) ?? 5).clamp(1, 50);
    final (dx, dy) = switch (args['direction']) {
      'up' => (0, -amount),
      'down' => (0, amount),
      'left' => (-amount, 0),
      'right' => (amount, 0),
      _ => throw const _ArgError('direction is up, down, left or right.'),
    };
    final p = _point(args);
    final r = await computer.scroll(
      dx: dx,
      dy: dy,
      x: p?.x,
      y: p?.y,
      modifiers: _modifiersOf(args),
      windowId: p == null ? null : _shot?.windowId,
      visible: args['visible'] == true,
      baselineSeq: baselineSeq,
    );
    return p == null ? r : 'scrolled ${args['direction']} $amount at image (${p.px},${p.py})';
  }

  Future<String> _open(Map<String, dynamic> args, {int? baselineSeq}) async {
    final target = (args['target'] as String?)?.trim() ?? '';
    if (target.isEmpty) throw const _ArgError('target is required (an app, URL or file).');
    return computer.open(target, visible: args['visible'] == true, baselineSeq: baselineSeq);
  }

  /// By pid, or by the name or bundle id of a running app.
  Future<String> _activate(Map<String, dynamic> args, {int? baselineSeq}) async {
    final visible = args['visible'] == true;
    final pid = _int(args['pid']);
    if (pid != null) return computer.activate(pid, visible: visible, baselineSeq: baselineSeq);
    final name = (args['app'] as String?)?.trim().toLowerCase() ?? '';
    if (name.isEmpty) throw const _ArgError('Give pid or app.');
    final apps = await computer.apps();
    bool named(Map<String, Object?> a, bool Function(String) test) =>
        test('${a['name']}'.toLowerCase()) || test('${a['bundleId']}'.toLowerCase());
    final app = apps.where((a) => named(a, (v) => v == name)).firstOrNull ??
        apps.where((a) => named(a, (v) => v.contains(name))).firstOrNull;
    final found = _int(app?['pid']);
    if (found == null) throw _ArgError('No running app "${args['app']}": open it instead.');
    return computer.activate(found, visible: visible, baselineSeq: baselineSeq);
  }

  // Helpers.

  /// The element index the model passed, checked against the last ui_tree; null when absent.
  int? _element(Map<String, dynamic> args) {
    if (args['index'] == null) return null;
    final index = _int(args['index']);
    if (index == null) throw const _ArgError('index is an [n] of the last ui_tree.');
    if (_tree?.line(index) == null) throw _ArgError('Unknown element [$index]: call ui_tree first.');
    return index;
  }

  /// region [x0, y0, x1, y1] in pixels of the last screenshot -> screen points [x, y, w, h], or
  /// null when absent.
  List<double>? _region(Object? region) {
    if (region == null) return null;
    if (region is! List || region.length != 4 || region.any((v) => v is! num)) {
      throw const _ArgError('region is [x0, y0, x1, y1] in pixels of the last screen image.');
    }
    final shot = _shot;
    if (shot == null) throw const _ArgError('region is in pixels of the last screen image: call screen first.');
    final [x0, y0, x1, y1] = region.cast<num>();
    if (x1 <= x0 || y1 <= y0) throw const _ArgError('region needs x1 > x0 and y1 > y0.');
    final p = shot.toScreen(x0, y0);
    return [p.x, p.y, (x1 - x0) * shot.scale, (y1 - y0) * shot.scale];
  }

  /// x,y pixels of the last screenshot -> screen points; null when absent and not [required].
  /// Throws [_ArgError] when unusable.
  ({double x, double y, num px, num py})? _point(
    Map<String, dynamic> args, {
    bool required = false,
    String names = 'x,y',
  }) {
    final px = args['x'], py = args['y'];
    if (px is! num || py is! num) {
      if (required) throw _ArgError('$names are required (pixels of the last screen image).');
      return null;
    }
    final shot = _shot;
    if (shot == null) throw _ArgError('$names are pixels of the last screen image: call screen first.');
    if (!shot.contains(px, py)) {
      throw _ArgError('$names outside the last screen image (${shot.width}×${shot.height}).');
    }
    final p = shot.toScreen(px, py);
    return (x: p.x, y: p.y, px: px.round(), py: py.round());
  }

  /// The element under a point, best effort: only used to describe the target.
  Future<HitElement?> _hit(({double x, double y, num px, num py}) p) async {
    try {
      return await computer.elementAt(p.x, p.y, windowId: _shot?.windowId);
    } on PlatformException {
      return null;
    }
  }

  static String _on(HitElement? hit) => hit == null ? '' : ' on ${hit.line} in ${hit.app}';

  static String? _modifiersOf(Map<String, dynamic> args) {
    final m = (args['modifiers'] as String?)?.trim();
    return m == null || m.isEmpty ? null : m;
  }

  static int? _int(Object? v) => v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);
}

class _ArgError implements Exception {
  const _ArgError(this.message);

  final String message;
}
