// A stdio MCP server for external_mcp_test.dart: echo says back its text and the MCP_TEST_SECRET
// environment variable. Optional --delay=<seconds> simulates a slow-starting server.
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';

Future<void> main(List<String> args) async {
  for (final arg in args) {
    if (arg.startsWith('--delay=')) {
      final secs = int.tryParse(arg.substring('--delay='.length)) ?? 0;
      if (secs > 0) await Future<void>.delayed(Duration(seconds: secs));
    }
  }
  final server = McpServer(
    const Implementation(name: 'echo', version: '1.0.0'),
    options: const McpServerOptions(capabilities: ServerCapabilities(tools: ServerCapabilitiesTools())),
  );
  server.registerTool(
    'echo',
    description: 'Says the text back.',
    inputSchema: JsonSchema.object(properties: {'text': JsonSchema.string()}, required: ['text']),
    callback: (args, extra) async => CallToolResult.fromContent(
        [TextContent(text: '${args['text']} / ${Platform.environment['MCP_TEST_SECRET']}')]),
  );
  server.registerTool(
    'fail',
    description: 'Always fails.',
    inputSchema: JsonSchema.object(properties: {}),
    callback: (args, extra) async => CallToolResult(content: [TextContent(text: 'it broke')], isError: true),
  );
  await server.connect(StdioServerTransport());
}
