import 'dart:convert';
import 'dart:typed_data';

import 'package:mcp_dart/mcp_dart.dart' show CallToolResult, Tool;

import '../tools/tool_provider.dart';
import 'display_mcp_server.dart';
import 'external_mcp.dart';

/// The brain's tools for external MCP servers: add, list and remove them (Minerva manages them
/// itself, there is no settings screen for this), see a server's tools and call them. Workers get
/// them [readOnly]: they can use the servers, not change them.
class McpTools extends ToolProvider {
  McpTools(this.mcp, {this.readOnly = false});

  final ExternalMcp mcp;
  final bool readOnly;

  @override
  late final List<McpTool> tools = [
    if (!readOnly) ...[_addTool, _removeTool],
    _listTool,
    _toolsTool,
    _callTool,
  ];

  static const _maxText = 30000;

  static const _addTool = McpTool(
    'mcp_add',
    'Add/replace an external MCP server (stdio command+args or HTTP url). '
        'Use {{vault:name.field}} for secrets. HTTP without Authorization uses OAuth '
        '(browser sign-in; same URL keeps it). Returns tools or failure.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Slug: letters, digits, _ or -.'},
        'description': {'type': 'string'},
        'command': {'type': 'string'},
        'args': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'env': {
          'type': 'object',
          'additionalProperties': {'type': 'string'},
        },
        'cwd': {'type': 'string', 'description': 'Default: home.'},
        'url': {'type': 'string'},
        'headers': {
          'type': 'object',
          'additionalProperties': {'type': 'string'},
          'description': 'Disables OAuth when set.',
        },
        'oauth_client_id': {
          'type': 'string',
          'description': 'Redirect http://127.0.0.1:28418/callback.',
        },
        'oauth_client_secret': {'type': 'string', 'description': 'Vault ref.'},
        'oauth_scope': {'type': 'string'},
      },
      'required': ['name'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: true,
      openWorldHint: true,
    ),
  );

  static const _removeTool = McpTool(
    'mcp_remove',
    'Remove an external MCP server; its OAuth sign-in is deleted and revoked.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: true,
      openWorldHint: true,
    ),
  );

  static const _listTool = McpTool(
    'mcp_list',
    'External MCP servers: name, description, how it runs, OAuth state, and its tools (or why it '
        'failed).',
    {'type': 'object', 'properties': {}},
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static const _toolsTool = McpTool(
    'mcp_tools',
    'An external MCP server\'s tools with their input schemas (read before mcp_call; a lost OAuth '
        'sign-in opens the browser and says so). tool: just that one.',
    {
      'type': 'object',
      'properties': {
        'server': {'type': 'string'},
        'tool': {'type': 'string'},
        'refresh': {'type': 'boolean', 'description': 'Ask the server again.'},
      },
      'required': ['server'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    ),
  );

  static const _callTool = McpTool(
    'mcp_call',
    'Call an external MCP server\'s tool. arguments: per its schema (mcp_tools); {{vault:name.field}} '
        'placeholders are filled in. A lost OAuth sign-in opens the browser and says so.',
    {
      'type': 'object',
      'properties': {
        'server': {'type': 'string'},
        'tool': {'type': 'string'},
        'arguments': {'type': 'object'},
      },
      'required': ['server', 'tool'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    ),
  );

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    try {
      switch (name) {
        case 'mcp_add' when !readOnly:
          return await _add(args);
        case 'mcp_remove' when !readOnly:
          final n = '${args['name'] ?? ''}';
          return await mcp.remove(n)
              ? ToolResult('removed MCP server $n')
              : ToolResult.error('error: no MCP server named "$n"');
        case 'mcp_list':
          return ToolResult(_list());
        case 'mcp_tools':
          final server = '${args['server'] ?? ''}';
          final only = args['tool'] as String?;
          final tools = await mcp.tools(server, refresh: args['refresh'] == true);
          final picked = only == null ? tools : tools.where((t) => t.name == only).toList();
          if (picked.isEmpty) {
            return ToolResult.error(only == null
                ? 'MCP server $server has no tools'
                : 'error: $server has no tool "$only"; it has ${tools.map((t) => t.name).join(', ')}');
          }
          return ToolResult(_cut(picked.map(_describeTool).join('\n\n')));
        case 'mcp_call':
          final arguments = args['arguments'];
          final r = await mcp.call('${args['server'] ?? ''}', '${args['tool'] ?? ''}',
              arguments is Map ? arguments.cast<String, dynamic>() : const {});
          return _result(r);
      }
    } catch (e) {
      return ToolResult.error('error: ${e is ArgumentError ? e.message : e}');
    }
    return ToolResult.error('error: unknown tool $name');
  }

  Future<ToolResult> _add(Map<String, dynamic> args) async {
    Map<String, String> strings(Object? o) =>
        o is Map ? {for (final e in o.entries) '${e.key}': '${e.value}'} : const {};
    String? text(Object? o) => o is String && o.trim().isNotEmpty ? o.trim() : null;
    final server = ExternalMcpServer(
      name: '${args['name'] ?? ''}'.trim(),
      description: text(args['description']) ?? '',
      command: text(args['command']),
      args: [for (final a in args['args'] as List? ?? const []) '$a'],
      env: strings(args['env']),
      cwd: text(args['cwd']),
      url: text(args['url']),
      headers: strings(args['headers']),
      oauthClientId: text(args['oauth_client_id']),
      oauthClientSecret: text(args['oauth_client_secret']),
      oauthScope: text(args['oauth_scope']),
    );
    await mcp.add(server);
    try {
      final tools = await mcp.tools(server.name);
      return ToolResult('added MCP server ${server.name} (${server.summary}); '
          '${tools.length} tools: ${tools.map((t) => t.name).join(', ')}');
    } catch (e) {
      final link = mcp.signInLinkOf(server.name);
      if (link != null) {
        return ToolResult('added MCP server ${server.name} (${server.summary}). It needs an OAuth sign-in: '
            'Minerva opened its sign-in page in the default browser ($link). Ask the user to sign in there '
            '(within 10 minutes); when they finish you get a "[mcp]" message with its tools.');
      }
      return ToolResult.error('saved MCP server ${server.name}, but it does not work yet: $e');
    }
  }

  String _list() {
    final servers = mcp.servers;
    if (servers.isEmpty) return 'no external MCP servers (add one with mcp_add)';
    return [
      for (final s in servers)
        [
          '${s.name}${s.description.isEmpty ? '' : ' — ${s.description}'}: ${s.summary}',
          if (s.env.isNotEmpty) '  env: ${s.env.keys.join(', ')}',
          if (s.headers.isNotEmpty) '  headers: ${s.headers.keys.join(', ')}',
          if (mcp.authOf(s.name) case final String auth) '  OAuth: $auth',
          switch ((mcp.toolsOf(s.name), mcp.errorOf(s.name))) {
            (final List<Tool> tools, _) => '  connected, ${tools.length} tools: ${tools.map((t) => t.name).join(', ')}',
            (_, final String error) => '  failed: ${error.split('\n').first}',
            _ => '  not connected yet (mcp_tools connects)',
          },
        ].join('\n'),
    ].join('\n');
  }

  static String _describeTool(Tool t) => [
        '${t.name}${t.description == null ? '' : ': ${t.description!.trim()}'}',
        'input: ${jsonEncode(t.inputSchema.toJson())}',
      ].join('\n');

  /// The text of a call's result, with its first PNG and JPEG images.
  static ToolResult _result(CallToolResult r) {
    final json = r.toJson();
    final parts = <String>[];
    Uint8List? png, jpeg;
    for (final c in json['content'] as List? ?? const []) {
      if (c is! Map) continue;
      switch (c['type']) {
        case 'text':
          parts.add('${c['text']}');
        case 'image' when c['data'] is String:
          final bytes = base64Decode(c['data'] as String);
          if (c['mimeType'] == 'image/png' && png == null) {
            png = bytes;
          } else if (c['mimeType'] == 'image/jpeg' && jpeg == null) {
            jpeg = bytes;
          } else {
            parts.add('[image ${c['mimeType']}, ${bytes.length} bytes]');
          }
        case 'resource' when c['resource'] is Map:
          final res = c['resource'] as Map;
          parts.add(res['text'] is String ? '${res['text']}' : '[resource ${res['uri']}]');
        case 'resource_link':
          parts.add('[resource ${c['uri']}${c['name'] == null ? '' : ' ${c['name']}'}]');
        default:
          parts.add('[${c['type']} content]');
      }
    }
    final structured = json['structuredContent'];
    if (parts.isEmpty && structured != null) parts.add(jsonEncode(structured));
    final text = _cut(parts.isEmpty ? '(no content)' : parts.join('\n'));
    return ToolResult(r.isError ? 'error: $text' : text, png: png, jpeg: jpeg, isError: r.isError);
  }

  static String _cut(String s) =>
      s.length <= _maxText ? s : '${s.substring(0, _maxText)}\n… (${s.length - _maxText} more characters cut)';
}
