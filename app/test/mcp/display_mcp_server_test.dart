import 'dart:convert';
import 'dart:typed_data';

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
        for (final t in displayToolSpecs) McpTool(t.name, t.description, t.inputSchema, annotations: t.annotations),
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

  test('a PNG result goes as the JPEG of toJpeg when that is smaller, else as the PNG', () async {
    final png = Uint8List.fromList(List.filled(100, 1));
    final small = Uint8List.fromList([0xff, 0xd8, 0xff]);
    Uint8List? answer = small;
    final seen = <Uint8List>[];
    final server = DisplayMcpServer(
      tools: const [
        McpTool('shot', 'A screenshot.', {'type': 'object', 'properties': {}}),
        McpTool('photo', 'A photo.', {'type': 'object', 'properties': {}}),
      ],
      handler: (name, _) => name == 'shot' ? ToolResult('png', png: png) : ToolResult('jpeg', jpeg: small),
      toJpeg: (p) async {
        seen.add(p);
        return answer;
      },
    );
    await server.start();
    addTearDown(server.stop);
    final client = McpClient(const Implementation(name: 'test', version: '1'));
    await client.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
    addTearDown(client.close);
    Future<ImageContent> image(String tool) async =>
        (await client.callTool(CallToolRequest(name: tool))).content.whereType<ImageContent>().single;

    var got = await image('shot');
    expect(got.mimeType, 'image/jpeg');
    expect(got.data, '/9j/');
    expect(seen, [png]);

    answer = Uint8List(200);
    expect((await image('shot')).mimeType, 'image/png');
    answer = null;
    got = await image('shot');
    expect(got.mimeType, 'image/png');
    expect(got.data.length, greaterThan(100));

    // A JPEG already is one: not encoded again.
    seen.clear();
    expect((await image('photo')).mimeType, 'image/jpeg');
    expect(seen, isEmpty);
  });

  group('deferred tools', () {
    const tools = [
      McpTool('show', 'Show a view.', {'type': 'object', 'properties': {}}),
      McpTool('routine', 'Reminders and routines.', {
        'type': 'object',
        'properties': {
          'action': {'type': 'string'},
          'tags': {'type': 'array'},
        },
      }),
    ];
    late List<(String, Map<String, dynamic>)> calls;
    late List<String> started;

    Future<McpClient> connect({required bool loader}) async {
      calls = [];
      started = [];
      final server = DisplayMcpServer(
        tools: tools,
        handler: (name, args) {
          calls.add((name, args));
          return ToolResult('ran $name');
        },
        onCall: started.add,
        deferred: const {'routine'},
        loader: loader,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(const Implementation(name: 'test', version: '1'));
      await client.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
      addTearDown(client.close);
      return client;
    }

    Future<CallToolResult> call(McpClient c, String name, Map<String, dynamic> args) =>
        c.callTool(CallToolRequest(name: name, arguments: args));
    String text(CallToolResult r) => r.content.whereType<TextContent>().map((t) => t.text).join();

    test('are listed without alwaysLoad, for the brain to load on demand', () async {
      final client = await connect(loader: false);
      final listed = {for (final t in (await client.listTools()).tools) t.name: t.toJson()['_meta']};
      expect(listed.keys, unorderedEquals(['show', 'routine']));
      expect(listed['show'], containsPair('anthropic/alwaysLoad', true));
      expect(listed['routine'], isNull);
      expect(text(await call(client, 'routine', {'action': 'list'})), 'ran routine');
    });

    test('in loader mode are reached through load_tools and use_tool', () async {
      final client = await connect(loader: true);
      final listed = (await client.listTools()).tools;
      expect(listed.map((t) => t.name), unorderedEquals(['show', 'load_tools', 'use_tool']));
      for (final t in listed) {
        expect(_arraysWithoutItems(t.inputSchema.toJson()), isEmpty, reason: t.name);
      }

      final loaded = text(await call(client, 'load_tools', {
        'names': ['routine', 'nope'],
      })).split('\n');
      final schema = jsonDecode(loaded.first) as Map<String, dynamic>;
      expect(schema['name'], 'routine');
      expect(schema['description'], 'Reminders and routines.');
      expect(_arraysWithoutItems(schema['input_schema']), isEmpty);
      expect(loaded.last, 'no such tools: nope');
      expect((await call(client, 'load_tools', {'names': ['show']})).isError, isTrue, reason: 'already loaded');
      expect(calls, isEmpty);

      expect(text(await call(client, 'use_tool', {'name': 'routine', 'args': {'action': 'create'}})), 'ran routine');
      expect(calls.single.$1, 'routine');
      expect(calls.single.$2, {'action': 'create'});
      expect(started, ['routine']);
      expect((await call(client, 'use_tool', {'name': 'routine', 'args': 'not an object'})).isError, isTrue);
      expect((await call(client, 'use_tool', {'name': 'nope'})).isError, isTrue);
      expect(text(await call(client, 'use_tool', {'name': 'show', 'args': {}})), 'ran show');
      expect(text(await call(client, 'show', {})), 'ran show');
    });
  });

  test('sends progress heartbeats for slow tools when the client asks for progress', () async {
    final server = DisplayMcpServer(
      tools: const [McpTool('slow', 'Slow tool.', {'type': 'object', 'properties': {}})],
      handler: (_, _) async {
        await Future<void>.delayed(const Duration(milliseconds: 95));
        return const ToolResult('slow done');
      },
      progressHeartbeat: const Duration(milliseconds: 25),
    );
    await server.start();
    addTearDown(server.stop);
    final client = McpClient(const Implementation(name: 'test', version: '1'));
    await client.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
    addTearDown(client.close);

    final ticks = <num>[];
    final res = await client.callTool(
      CallToolRequest(name: 'slow', arguments: const {}),
      options: RequestOptions(onprogress: (p) => ticks.add(p.progress)),
    );
    expect((res.content.first as TextContent).text, 'slow done');
    expect(ticks.length, greaterThanOrEqualTo(2));
    for (var i = 1; i < ticks.length; i++) {
      expect(ticks[i], greaterThan(ticks[i - 1]));
    }
  });
}
