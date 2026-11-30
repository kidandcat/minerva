import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/mcp/external_mcp.dart';
import 'package:minerva/mcp/mcp_tools.dart';

void main() {
  late Directory dir;
  // Placeholders for the fake vault below (split so no tool fills them in while editing).
  const secret = '{{' 'vault:t.v}}';
  const missing = '{{' 'vault:missing.x}}';
  String fill(String s) {
    if (s.contains(missing)) throw StateError('unknown vault placeholder $missing');
    return s.replaceAll(secret, 's3cret');
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('mcp_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('adds a stdio server, fills the vault into its env and arguments, calls it, removes it', () async {
    final mcp = ExternalMcp('${dir.path}/mcp_servers.json', fill: fill);
    final tools = McpTools(mcp);
    final added = await tools.call('mcp_add', {
      'name': 'echo',
      'description': 'test server',
      'command': 'dart',
      'args': ['run', 'test/mcp/echo_server.dart'],
      'env': {'MCP_TEST_SECRET': secret},
      'cwd': Directory.current.path,
    });
    expect(added.isError, isFalse, reason: added.text);
    expect(added.text, contains('2 tools: echo, fail'));

    // Saved with the placeholder, owner-only.
    final file = File('${dir.path}/mcp_servers.json');
    final saved = jsonDecode(file.readAsStringSync()) as Map;
    expect(saved['mcpServers']['echo']['env']['MCP_TEST_SECRET'], secret);
    expect((await Process.run('stat', ['-f', '%Lp', file.path])).stdout.toString().trim(), '600');

    final listed = await tools.call('mcp_list', {});
    expect(listed.text, contains('echo — test server: stdio dart run test/mcp/echo_server.dart'));
    expect(listed.text, contains('connected, 2 tools'));
    expect(listed.text, isNot(contains('s3cret')));

    final schema = await tools.call('mcp_tools', {'server': 'echo', 'tool': 'echo'});
    expect(schema.text, contains('echo: Says the text back.'));
    expect(schema.text, contains('"required":["text"]'));

    final r = await tools.call('mcp_call', {
      'server': 'echo',
      'tool': 'echo',
      'arguments': {'text': 'hi $secret'},
    });
    expect(r.isError, isFalse, reason: r.text);
    expect(r.text, 'hi s3cret / s3cret');

    final failed = await tools.call('mcp_call', {'server': 'echo', 'tool': 'fail', 'arguments': {}});
    expect(failed.isError, isTrue);
    expect(failed.text, 'error: it broke');

    // A fresh instance reads the file back.
    final again = ExternalMcp(file.path, fill: fill);
    await again.load();
    expect(again['echo']?.args, ['run', 'test/mcp/echo_server.dart']);

    final removed = await tools.call('mcp_remove', {'name': 'echo'});
    expect(removed.text, 'removed MCP server echo');
    expect((await tools.call('mcp_list', {})).text, contains('no external MCP servers'));
    expect((await tools.call('mcp_call', {'server': 'echo', 'tool': 'echo'})).isError, isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a stdio server that takes longer than 5 s to start still connects', () async {
    final tools = McpTools(ExternalMcp('${dir.path}/mcp_servers.json', fill: fill));
    final added = await tools.call('mcp_add', {
      'name': 'slow',
      'description': 'test server',
      'command': 'sh',
      'args': ['-c', 'sleep 6; exec dart run test/mcp/echo_server.dart'],
      'cwd': Directory.current.path,
    });
    expect(added.isError, isFalse, reason: added.text);
    expect(added.text, contains('2 tools: echo, fail'));
    await tools.call('mcp_remove', {'name': 'slow'});
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('reaches an HTTP server, and a server that fails stays saved with the reason', () async {
    final http = DisplayMcpServer(
      tools: const [McpTool('ping', 'Answers pong.', {'type': 'object', 'properties': {}})],
      handler: (name, args) => const ToolResult('pong'),
    );
    await http.start();
    addTearDown(http.stop);
    final mcp = ExternalMcp('${dir.path}/mcp_servers.json', fill: fill);
    final tools = McpTools(mcp);
    final added = await tools.call('mcp_add', {
      'name': 'web',
      'url': http.url,
      'headers': {'Authorization': 'Bearer $secret'},
    });
    expect(added.text, contains('1 tools: ping'));
    expect((await tools.call('mcp_call', {'server': 'web', 'tool': 'ping'})).text, 'pong');
    await mcp.closeAll();

    final broken = await tools.call('mcp_add', {
      'name': 'broken',
      'command': 'dart',
      'args': ['run', 'test/mcp/echo_server.dart'],
      'env': {'X': missing},
    });
    expect(broken.isError, isTrue);
    expect(broken.text, contains('unknown vault placeholder'));
    expect((await tools.call('mcp_list', {})).text, contains('broken: stdio dart run'));
  });

  test('workers get the servers read-only', () {
    final names = McpTools(ExternalMcp('${dir.path}/x.json', fill: fill), readOnly: true).tools.map((t) => t.name);
    expect(names, ['mcp_list', 'mcp_tools', 'mcp_call']);
  });
}
