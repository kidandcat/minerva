import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/mcp/display_mcp_server.dart';

void main() {
  test('the URL has a 128-bit secret path, and mask hides it', () async {
    final server = DisplayMcpServer(tools: const [], handler: (_, _) => const ToolResult('ok'));
    await server.start();
    addTearDown(server.stop);
    final m = RegExp(r'^http://127\.0\.0\.1:\d+/mcp/([0-9a-f]+)$').firstMatch(server.url)!;
    expect(m.group(1), hasLength(32));
    final line = 'listening on ${server.url} and more';
    expect(DisplayMcpServer.mask(line), isNot(contains(m.group(1)!)));
    expect(DisplayMcpServer.mask(line), contains('/mcp/… and more'));
  });
}
