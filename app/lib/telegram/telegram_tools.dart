import '../app/host_platform.dart';

import '../mcp/display_mcp_server.dart';
import '../tools/tool_provider.dart';
import 'telegram.dart';
import '../tools/command_tools.dart';

/// The Telegram channel's brain tool: send the user files and photos in their chat with the bot
/// (the same chat their written messages come from).
class TelegramTools extends ToolProvider {
  TelegramTools(this.telegram, {String? home, this.protect = const []})
      : home = home ?? HostPlatform.homeDir();

  final Telegram telegram;
  final String home;

  /// Minerva's own secret files: never sent ([CommandTools.guard]).
  final List<String> protect;

  @override
  final List<McpTool> tools = const [_sendFileTool];

  static const _sendFileTool = McpTool(
    'telegram_send_file',
    'Send the user files on Telegram (Minerva\'s bot chat). Images go as photos, the rest (or over '
        '10 MB) as documents; 50 MB max each; several go as albums of up to 10.',
    {
      'type': 'object',
      'properties': {
        'path': {'type': 'string', 'description': 'Absolute or relative to home.'},
        'more_paths': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'caption': {'type': 'string'},
        'as': {
          'type': 'string',
          'enum': ['photo', 'document'],
          'description': 'document: the original file. Default: by type.',
        },
      },
      'required': ['path'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: true,
    ),
  );

  String _path(String p) => HostPlatform.resolvePath(p, home: home);

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name != _sendFileTool.name) return ToolResult.error('error: unknown tool $name');
    final paths = [
      '${args['path'] ?? ''}'.trim(),
      if (args['more_paths'] is List) for (final p in args['more_paths'] as List) '$p'.trim(),
    ].where((p) => p.isNotEmpty).map(_path).toList();
    if (paths.isEmpty) return const ToolResult.error('error: path is required');
    for (final p in paths) {
      final refused = CommandTools.guard(p, protect);
      if (refused != null) return ToolResult.error(refused);
    }
    final as = args['as'] as String?;
    if (as != null && as != 'photo' && as != 'document') {
      return const ToolResult.error('error: as must be "photo" or "document"');
    }
    try {
      final sent = await telegram.sendFiles(paths, caption: args['caption'] as String?, as: as);
      return ToolResult('sent to the user on Telegram: ${sent.join('; ')}');
    } on TelegramException catch (e) {
      return ToolResult.error('error: not sent: ${e.message}');
    }
  }
}
