import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:minerva/display/tool_specs.dart';
import 'package:minerva/mcp/display_mcp_server.dart';

/// Where in [schema] an array has no `items` (what Gemini refuses).
List<String> _arraysWithoutItems(Object? schema, [String path = r'$']) {
  final found = <String>[];
  if (schema is List) {
    for (var i = 0; i < schema.length; i++) {
      found.addAll(_arraysWithoutItems(schema[i], '$path[$i]'));
    }
  } else if (schema is Map) {
    if (schema['type'] == 'array' && !schema.containsKey('items')) found.add(path);
    for (final e in schema.entries) {
      found.addAll(_arraysWithoutItems(e.value, '$path.${e.key}'));
    }
  }
  return found;
}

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

  test('every array in a schema gets items, however deep, and the rest is kept', () {
    final schema = DisplayMcpServer.portableSchema({
      'type': 'object',
      'properties': {
        'append': {'type': 'array', 'description': 'Anything.'},
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'rows': {
          'type': 'array',
          'items': {'type': 'array'},
        },
        'body': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'items': {'type': 'array'},
            },
          },
        },
        'either': {
          'anyOf': [
            {'type': 'string'},
            {'type': ['array', 'null']},
          ],
        },
        'env': {
          'type': 'object',
          'additionalProperties': {'type': 'array'},
        },
        'data': <String, dynamic>{},
      },
    });
    expect(_arraysWithoutItems(schema), isEmpty);
    final p = schema['properties'] as Map;
    expect(p['append'], {'type': 'array', 'description': 'Anything.', 'items': <String, dynamic>{}});
    expect(p['tags'], {
      'type': 'array',
      'items': {'type': 'string'},
    });
    expect((p['either'] as Map)['anyOf'][1], containsPair('items', <String, dynamic>{}));
    expect(p['data'], <String, dynamic>{});
  });

  test('the display tools have no array without items', () {
    for (final t in displayToolSpecs) {
      expect(_arraysWithoutItems(t.inputSchema), isEmpty, reason: t.name);
    }
  });

  test('the tools listed over MCP have items on every array', () async {
    final server = DisplayMcpServer(
      tools: [
        for (final t in displayToolSpecs) McpTool(t.name, t.description, t.inputSchema),
        const McpTool('loose', 'A tool written without items.', {
          'type': 'object',
          'properties': {
            'list': {'type': 'array'},
          },
        }),
      ],
      handler: (_, _) => const ToolResult('ok'),
    );
    await server.start();
    addTearDown(server.stop);
    final client = McpClient(const Implementation(name: 'test', version: '1'));
    await client.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
    addTearDown(client.close);
    final tools = (await client.listTools()).tools;
    expect(tools.map((t) => t.name), containsAll(['show', 'update', 'loose']));
    for (final t in tools) {
      expect(_arraysWithoutItems(t.inputSchema.toJson()), isEmpty, reason: t.name);
    }
  });
}
