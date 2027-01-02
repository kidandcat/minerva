import 'dart:convert';

import '../mcp/display_mcp_server.dart';
import '../tools/tool_provider.dart';
import '../vault/vault.dart';
import 'phone_host.dart';

/// Computer use's hands on the phone: the same as the Mac's computer tools, run on the connected
/// phone over the link (lib/remote/phone_control.dart there, with its accessibility service).
///
/// They only work while a phone is connected: otherwise they say so at once. x,y are pixels of
/// the last phone_screen image, and phone_ui_tree's bounds are in the same pixels.
class PhoneTools extends ToolProvider {
  PhoneTools({
    required this.phone,
    this.vault,
    this.settle = const Duration(milliseconds: 300),
    this.interStep = const Duration(milliseconds: 150),
  });

  /// The paired phone, if any.
  final PhoneHost? Function() phone;

  /// Whether a phone with phone control is currently connected and active.
  bool get isConnected {
    final p = phone();
    return p != null && p.active && p.control != null;
  }

  /// Fills `{{vault:name.field}}` placeholders in phone_type (design §3.9).
  final Vault? vault;

  /// Wait after an action so the phone's UI reacts before the brain looks again.
  final Duration settle;

  /// Short pause between consecutive steps in `phone_batch`.
  final Duration interStep;

  static const _actions = {'phone_click', 'phone_type', 'phone_key', 'phone_scroll', 'phone_swipe', 'phone_open'};
  static const _maxBatchSteps = 12;

  static const _index = {'type': 'integer'};
  static const _px = {'type': 'number'};
  static const _tree = {'type': 'boolean'};

  @override
  final List<McpTool> tools = const [
    McpTool(
      'phone_ui_tree',
      'Phone only (while the user is on it): UI of the app in front, lines `[n] Role "label" = '
          '"value" flags (x,y w×h)`; n is the index for phone_click/type/scroll. all: every window '
          '(keyboard, bars, dialogs).',
      {
        'type': 'object',
        'properties': {
          'all': {'type': 'boolean'},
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
      'phone_click',
      'Phone: tap index (preferred) or x,y. long: long-press. tree: return updated phone_ui_tree.',
      {
        'type': 'object',
        'properties': {
          'index': _index,
          'x': _px,
          'y': _px,
          'long': {'type': 'boolean'},
          'tree': _tree,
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
      'phone_type',
      'Phone: set text of index or focused field (append adds; trailing "\\n" sends). '
          '{{vault:name.field}} supported. tree: return phone_ui_tree.',
      {
        'type': 'object',
        'properties': {
          'text': {'type': 'string'},
          'index': _index,
          'append': {'type': 'boolean'},
          'tree': _tree,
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
      'phone_key',
      'Phone: press back, home, recents, notifications, quick_settings, power, lock or enter. tree: return phone_ui_tree.',
      {
        'type': 'object',
        'properties': {
          'key': {
            'type': 'string',
            'enum': ['back', 'home', 'recents', 'notifications', 'quick_settings', 'power', 'lock', 'enter'],
          },
          'tree': _tree,
        },
        'required': ['key'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'phone_scroll',
      'Phone: scroll index or x,y. tree: return phone_ui_tree.',
      {
        'type': 'object',
        'properties': {
          'direction': {
            'type': 'string',
            'enum': ['up', 'down', 'left', 'right'],
          },
          'index': _index,
          'x': _px,
          'y': _px,
          'tree': _tree,
        },
        'required': ['direction'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'phone_swipe',
      'Phone: swipe x1,y1 to x2,y2 in ms (default 300). tree: return phone_ui_tree.',
      {
        'type': 'object',
        'properties': {
          'x1': _px,
          'y1': _px,
          'x2': _px,
          'y2': _px,
          'ms': {'type': 'integer'},
          'tree': _tree,
        },
        'required': ['x1', 'y1', 'x2', 'y2'],
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'phone_screen',
      'Phone only: screenshot. x,y of the phone tools (and phone_ui_tree) are its pixels.',
      {'type': 'object', 'properties': {}},
      annotations: McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'phone_open',
      'Phone: open app, URI or intent. tree: return phone_ui_tree.',
      {
        'type': 'object',
        'properties': {
          'target': {'type': 'string'},
          'action': {'type': 'string'},
          'data': {'type': 'string'},
          'package': {'type': 'string'},
          'extras': {'type': 'object'},
          'tree': _tree,
        },
      },
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'phone_apps',
      'Phone: front, recent and installed apps.',
      {'type': 'object', 'properties': {}},
      annotations: McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'phone_batch',
      'Run phone actions in order (stops on error): phone_click, phone_type, phone_key, '
          'phone_scroll, phone_swipe, phone_open, wait. tree or screenshot inspects once at the end.',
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
                  'enum': ['phone_click', 'phone_type', 'phone_key', 'phone_scroll', 'phone_swipe', 'phone_open', 'wait'],
                },
                'args': {'type': 'object'},
              },
              'required': ['action'],
            },
          },
          'tree': _tree,
          'screenshot': {'type': 'boolean'},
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
    final p = phone();
    if (p == null || !p.active) {
      return const ToolResult.error('error: no phone is connected. The phone tools work only while the user '
          'talks through the phone app ([phone WxH] in their message); use the Mac\'s tools.');
    }
    if (p.control == null) {
      return const ToolResult.error('error: the phone app is too old for phone control: the user needs '
          'the new Minerva APK on the phone.');
    }
    if (name == 'phone_batch') return _batch(p, args);
    return _callSingle(p, name, args, wantTree: args['tree'] == true, wait: _actions.contains(name) ? settle : Duration.zero);
  }

  Future<ToolResult> _callSingle(
    PhoneHost p,
    String name,
    Map<String, dynamic> args, {
    required bool wantTree,
    required Duration wait,
  }) async {
    final clean = Map<String, dynamic>.of(args)..remove('tree');
    var sent = clean;
    var secret = false;
    if (name == 'phone_type') {
      final text = clean['text'];
      if (text is! String || text.isEmpty) return const ToolResult.error('error: text is required');
      try {
        final typed = vault?.substitute(text) ?? text;
        secret = typed != text;
        sent = {...clean, 'text': typed};
      } on VaultException catch (e) {
        return ToolResult.error('error: $e');
      }
    }
    // A screenshot may wait for the user to allow screen capture on the phone (before Android 11).
    final m = await p.call(name, sent,
        timeout: name == 'phone_screen' ? const Duration(seconds: 75) : const Duration(seconds: 20));
    if (m == null) return const ToolResult.error('error: the phone did not answer (it may have disconnected).');
    var text = '${m['text'] ?? ''}';
    // Not even the length of a credential goes back.
    if (secret) text = text.replaceFirst(RegExp(r'typed \d+ characters'), 'typed the text with its vault values');
    if (m['error'] == true) return ToolResult.error(text);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
    if (wantTree && _actions.contains(name)) {
      final tree = await p.call('phone_ui_tree', const {}, timeout: const Duration(seconds: 20));
      if (tree != null && tree['error'] != true && (tree['text'] as String? ?? '').isNotEmpty) {
        text = '$text\n${tree['text']}';
      }
    }
    final png = m['png'];
    return ToolResult(text, png: png is String ? base64Decode(png) : null);
  }

  Future<ToolResult> _batch(PhoneHost p, Map<String, dynamic> args) async {
    final steps = args['steps'];
    if (steps is! List || steps.isEmpty) return const ToolResult.error('error: steps must be a non-empty list');
    if (steps.length > _maxBatchSteps) {
      return const ToolResult.error('error: phone_batch accepts at most $_maxBatchSteps steps');
    }
    final log = <String>[];
    for (var i = 0; i < steps.length; i++) {
      final raw = steps[i];
      if (raw is! Map) return ToolResult.error('error: step ${i + 1} must be an object');
      final action = '${raw['action'] ?? ''}'.trim();
      final stepArgs = raw['args'] is Map ? (raw['args'] as Map).cast<String, dynamic>() : <String, dynamic>{};
      if (action == 'wait') {
        final sec = stepArgs['seconds'] is num ? (stepArgs['seconds'] as num).clamp(0, 10) : 0.5;
        await Future<void>.delayed(Duration(milliseconds: (sec * 1000).round()));
        log.add('waited ${sec}s');
        continue;
      }
      if (!_actions.contains(action)) {
        return ToolResult.error('${log.isEmpty ? '' : '${log.join('\n')}\n'}step ${i + 1} failed: unsupported action "$action"');
      }
      final isLast = i == steps.length - 1;
      final r = await _callSingle(p, action, stepArgs, wantTree: false, wait: isLast ? settle : interStep);
      if (r.isError) {
        final done = log.isEmpty ? '' : '${log.join('\n')}\n';
        return ToolResult.error('${done}step ${i + 1} ($action) failed: ${r.text}');
      }
      log.add(r.text);
    }
    var summary = log.join('\n');
    if (args['screenshot'] == true) {
      final shot = await p.call('phone_screen', const {}, timeout: const Duration(seconds: 75));
      if (shot != null && shot['error'] != true) {
        final png = shot['png'];
        final t = '${shot['text'] ?? ''}';
        return ToolResult(t.isEmpty ? summary : '$summary\n$t', png: png is String ? base64Decode(png) : null);
      }
    } else if (args['tree'] == true) {
      final tree = await p.call('phone_ui_tree', const {}, timeout: const Duration(seconds: 20));
      if (tree != null && tree['error'] != true && (tree['text'] as String? ?? '').isNotEmpty) {
        summary = '$summary\n${tree['text']}';
      }
    }
    return ToolResult(summary);
  }
}
