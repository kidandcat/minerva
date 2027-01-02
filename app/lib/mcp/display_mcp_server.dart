import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mcp_dart/mcp_dart.dart';

import 'tool_annotations.dart';
export 'tool_annotations.dart';

/// A tool exposed to the brain over MCP.
class McpTool {
  const McpTool(this.name, this.description, this.inputSchema, {this.annotations});

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final McpToolAnnotations? annotations;
}

/// What a tool returns: text, optionally an image (PNG or JPEG), and an error flag.
class ToolResult {
  const ToolResult(this.text, {this.png, this.jpeg, this.isError = false, this.yielded = false});

  const ToolResult.error(this.text)
      : png = null,
        jpeg = null,
        isError = true,
        yielded = false;

  final String text;
  final Uint8List? png;
  final Uint8List? jpeg;
  final bool isError;

  /// True when an action paused because the user interacted with the screen and returned a fresh
  /// observation instead of running the stale action.
  final bool yielded;
}

typedef ToolHandler = FutureOr<ToolResult> Function(String name, Map<String, dynamic> args);

/// The app's embedded MCP server (streamable HTTP on 127.0.0.1, random port and a 128-bit secret
/// path). The secret is the only credential: it reaches the brains through a private file
/// (Claude Code) or their stdin (Antigravity, Codex), never the command line nor the log.
///
/// Every capability the brain gets (display, commands, computer use, files) is served from here,
/// so any MCP-capable brain (Claude Code today, others later) can use the same tools.
class DisplayMcpServer {
  DisplayMcpServer({
    required this.tools,
    required this.handler,
    this.onCall,
    this.toJpeg,
    this.deferred = const {},
    this.loader = false,
    this.progressHeartbeat = const Duration(seconds: 15),
  });

  final List<McpTool> tools;
  final ToolHandler handler;

  /// Tools the brain loads only when it needs them (Claude Code's tool search): it sees their
  /// names, not their schemas, until then. The rest load upfront.
  final Set<String> deferred;

  /// Serve [deferred] through [loadTool] and [useTool] instead of as tools of their own, for brains
  /// that cannot defer MCP tools themselves: Antigravity loads every tool of a server it is given
  /// upfront and silently drops the ones past its tool budget (design §3.1.4).
  final bool loader;

  /// Interval for MCP `notifications/progress` heartbeats while a tool call waits (when the client
  /// sent a progressToken), so long tools such as worker-launched `computer_use` do not time out.
  final Duration progressHeartbeat;

  /// Reads deferred tools' descriptions and schemas (loader mode).
  static const loadTool = McpTool(
    'load_tools',
    'Load tools listed under "More tools": their descriptions and input schemas. Then call them with use_tool.',
    {
      'type': 'object',
      'properties': {
        'names': {'type': 'array', 'items': {'type': 'string'}},
      },
      'required': ['names'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  /// Calls a deferred tool (loader mode).
  static const useTool = McpTool(
    'use_tool',
    'Call a tool loaded with load_tools.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
        'args': {'type': 'object', 'description': 'Its arguments, per the schema load_tools gave.'},
      },
      'required': ['name'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    ),
  );

  /// How a brain on a loader-mode server reaches the deferred tools, for its prompt.
  static const loaderHint = 'read their schemas with load_tools, then call them with use_tool';

  /// What the brain sees upfront: every tool but [deferred], plus [loadTool] and [useTool] in
  /// loader mode (all of [tools] otherwise; the brain defers [deferred] itself).
  List<McpTool> get listed => loader
      ? [for (final t in tools) if (!deferred.contains(t.name)) t, if (deferred.isNotEmpty) ...[loadTool, useTool]]
      : tools;

  /// A result's PNG as a JPEG of the same pixels, or null to keep the PNG (see ToolImages). The
  /// model pays the same tokens either way, but the brain's transcript keeps every image until
  /// it is compacted, and is read back whole when the brain resumes.
  final Future<Uint8List?> Function(Uint8List png)? toJpeg;

  /// Notified when a tool call arrives (for timing and the thinking strip).
  final void Function(String name)? onCall;

  StreamableMcpServer? _server;
  final String _secret = List.generate(32, (_) => Random.secure().nextInt(16).toRadixString(16)).join();

  /// [text] with the secret paths of MCP URLs hidden.
  static String mask(String text) => text.replaceAll(RegExp(r'/mcp/[0-9a-f]{8,}'), '/mcp/…');

  static bool _logMasked = false;

  String get url => 'http://127.0.0.1:${_server!.boundPort}/mcp/$_secret';

  Future<void> start() async {
    if (!_logMasked) {
      // mcp_dart logs the URL it listens on (with the secret path) to stderr, which is the log file.
      _logMasked = true;
      setMcpLogHandler((name, level, message) => stderr.writeln('[${level.name.toUpperCase()}][$name] ${mask(message)}'));
    }
    final server = StreamableMcpServer(
      serverFactory: (_) => _build(),
      host: '127.0.0.1',
      port: 0,
      path: '/mcp/$_secret',
      allowedHosts: const {'localhost', '127.0.0.1'},
    );
    await server.start();
    _server = server;
  }

  Future<void> stop() async => _server?.stop();

  McpServer _build() {
    final server = McpServer(
      const Implementation(name: 'minerva', version: '0.1.0'),
      options: const McpServerOptions(protocol: McpProtocol.stable),
    );
    for (final t in listed) {
      final hints = t.annotations;
      server.registerTool(
        t.name,
        description: t.description,
        inputSchema: JsonObject.fromJson(portableSchema(t.inputSchema)),
        annotations: hints == null
            ? null
            : ToolAnnotations(
                readOnlyHint: hints.readOnlyHint,
                destructiveHint: hints.destructiveHint,
                idempotentHint: hints.idempotentHint,
                openWorldHint: hints.openWorldHint,
              ),
        // Claude Code and Antigravity load MCP tools on demand unless told otherwise.
        meta: deferred.contains(t.name) ? null : const {'antigravity/alwaysLoad': true, 'anthropic/alwaysLoad': true},
        callback: (args, extra) => switch (t.name) {
          _ when !loader || deferred.isEmpty => _run(t.name, Map<String, dynamic>.from(args), extra),
          'load_tools' => _load(args['names']),
          'use_tool' => _use(args['name'], args['args'], extra),
          _ => _run(t.name, Map<String, dynamic>.from(args), extra),
        },
      );
    }
    return server;
  }

  /// Invokes [name] directly in-process (for non-MCP brains such as [OmlxSession]),
  /// honoring loader-mode `load_tools`/`use_tool`, [onCall] and [toJpeg].
  Future<ToolResult> invokeTool(String name, Map<String, dynamic> args) async {
    if (loader && deferred.isNotEmpty) {
      if (name == 'load_tools') {
        final r = _loadResult(args['names']);
        return ToolResult(r.text, isError: r.isError);
      }
      if (name == 'use_tool') {
        final target = args['name'];
        if (!tools.any((t) => t.name == target)) {
          return ToolResult.error('error: no such tool: $target (the "More tools" list has them)');
        }
        return invokeTool('$target', args['args'] is Map ? Map<String, dynamic>.from(args['args'] as Map) : {});
      }
    }
    onCall?.call(name);
    ToolResult r;
    try {
      r = await handler(name, args);
    } catch (e) {
      r = ToolResult.error('error: $e');
    }
    var png = r.png, jpeg = r.jpeg;
    final encode = toJpeg;
    if (png != null && jpeg == null && encode != null) {
      final smaller = await encode(png);
      if (smaller != null && smaller.length < png.length) (png, jpeg) = (null, smaller);
    }
    return ToolResult(r.text, png: png, jpeg: jpeg, isError: r.isError);
  }

  Future<CallToolResult> _run(String name, Map<String, dynamic> args, [RequestHandlerExtra? extra]) async {
    onCall?.call(name);
    Timer? heartbeat;
    if (extra != null && extra.meta?['progressToken'] != null && progressHeartbeat > Duration.zero) {
      var tick = 0;
      heartbeat = Timer.periodic(progressHeartbeat, (_) {
        if (extra.signal.aborted) {
          heartbeat?.cancel();
          return;
        }
        tick++;
        unawaited(Future.sync(() => extra.sendProgress(tick.toDouble())).catchError((_) {}));
      });
    }
    ToolResult r;
    try {
      r = await handler(name, args);
    } catch (e) {
      r = ToolResult.error('error: $e');
    } finally {
      heartbeat?.cancel();
    }
    var png = r.png, jpeg = r.jpeg;
    final encode = toJpeg;
    if (png != null && jpeg == null && encode != null) {
      final smaller = await encode(png);
      if (smaller != null && smaller.length < png.length) (png, jpeg) = (null, smaller);
    }
    return CallToolResult(
      content: [
        TextContent(text: r.text),
        if (png != null) ImageContent(data: base64Encode(png), mimeType: 'image/png'),
        if (jpeg != null) ImageContent(data: base64Encode(jpeg), mimeType: 'image/jpeg'),
      ],
      isError: r.isError,
    );
  }

  static CallToolResult _error(String text) => CallToolResult(content: [TextContent(text: text)], isError: true);

  McpTool? _deferredTool(Object? name) =>
      deferred.contains(name) ? tools.where((t) => t.name == name).firstOrNull : null;

  ({String text, bool isError}) _loadResult(Object? names) {
    final wanted = [if (names is List) for (final n in names) '$n'];
    final found = [for (final n in wanted) ?_deferredTool(n)];
    final missing = [for (final n in wanted) if (_deferredTool(n) == null) n];
    if (found.isEmpty) {
      return (text: 'error: no such tools: ${missing.join(', ')} (the "More tools" list has them)', isError: true);
    }
    return (
      text: [
        for (final t in found)
          jsonEncode({'name': t.name, 'description': t.description, 'input_schema': portableSchema(t.inputSchema)}),
        if (missing.isNotEmpty) 'no such tools: ${missing.join(', ')}',
      ].join('\n'),
      isError: false,
    );
  }

  /// The descriptions and schemas of the deferred tools among [names], one JSON object a line.
  Future<CallToolResult> _load(Object? names) async {
    final r = _loadResult(names);
    return r.isError ? _error(r.text) : CallToolResult(content: [TextContent(text: r.text)]);
  }

  /// Calls [name], deferred or not (a model may call a listed tool through use_tool too).
  Future<CallToolResult> _use(Object? name, Object? args, [RequestHandlerExtra? extra]) async {
    if (!tools.any((t) => t.name == name)) return _error('error: no such tool: $name (the "More tools" list has them)');
    return _run('$name', args is Map ? Map<String, dynamic>.from(args) : {}, extra);
  }

  /// A copy of [schema] acceptable to every brain: Gemini (Antigravity) refuses the whole
  /// request, every turn, over one array without `items` anywhere in a tool's schema ("…items:
  /// missing field"), so each such array gets `items: {}` (any item), which means the same.
  static Map<String, dynamic> portableSchema(Map<String, dynamic> schema) {
    // Round-trip through JSON: nested const maps are not Map<String, dynamic>.
    final copy = jsonDecode(jsonEncode(schema)) as Map<String, dynamic>;
    void fix(Object? s) {
      if (s is List) {
        s.forEach(fix);
        return;
      }
      if (s is! Map) return;
      final type = s['type'];
      if ((type == 'array' || (type is List && type.contains('array'))) && !s.containsKey('items')) {
        s['items'] = <String, dynamic>{};
      }
      for (final key in const ['items', 'additionalProperties', 'not', 'anyOf', 'oneOf', 'allOf', 'prefixItems']) {
        fix(s[key]);
      }
      for (final key in const ['properties', 'patternProperties', r'$defs', 'definitions']) {
        final m = s[key];
        if (m is Map) m.values.forEach(fix);
      }
    }

    fix(copy);
    return copy;
  }
}
