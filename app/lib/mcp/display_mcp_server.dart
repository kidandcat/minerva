import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mcp_dart/mcp_dart.dart';

/// A tool exposed to the brain over MCP.
class McpTool {
  const McpTool(this.name, this.description, this.inputSchema);

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
}

/// What a tool returns: text, optionally an image (PNG or JPEG), and an error flag.
class ToolResult {
  const ToolResult(this.text, {this.png, this.jpeg, this.isError = false});

  const ToolResult.error(this.text)
      : png = null,
        jpeg = null,
        isError = true;

  final String text;
  final Uint8List? png;
  final Uint8List? jpeg;
  final bool isError;
}

typedef ToolHandler = FutureOr<ToolResult> Function(String name, Map<String, dynamic> args);

/// The app's embedded MCP server (streamable HTTP on 127.0.0.1, random port and a 128-bit secret
/// path). The secret is the only credential: it reaches the brains through a private file
/// (Claude Code) or their stdin (Antigravity, Codex), never the command line nor the log.
///
/// Every capability the brain gets (display, commands, computer use, files) is served from here,
/// so any MCP-capable brain (Claude Code today, others later) can use the same tools.
class DisplayMcpServer {
  DisplayMcpServer({required this.tools, required this.handler, this.onCall, this.toJpeg});

  final List<McpTool> tools;
  final ToolHandler handler;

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
    for (final t in tools) {
      server.registerTool(
        t.name,
        description: t.description,
        inputSchema: JsonObject.fromJson(portableSchema(t.inputSchema)),
        // Antigravity loads MCP tools on demand unless told otherwise: Minerva's are always at hand.
        meta: const {'antigravity/alwaysLoad': true},
        callback: (args, extra) async {
          onCall?.call(t.name);
          ToolResult r;
          try {
            r = await handler(t.name, Map<String, dynamic>.from(args));
          } catch (e) {
            r = ToolResult.error('error: $e');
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
        },
      );
    }
    return server;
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
