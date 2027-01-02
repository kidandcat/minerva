import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/brain/gemini_computer_session.dart';
import 'package:minerva/brain/omlx_session.dart';
import 'package:minerva/camera/camera_tools.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/contacts/contact_tools.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/mcp/external_mcp.dart';
import 'package:minerva/mcp/mcp_tools.dart';
import 'package:minerva/mcp/tool_catalog.dart';
import 'package:minerva/projects/project_views.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/phone_tools.dart';
import 'package:minerva/routines/routines.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/telegram/telegram.dart';
import 'package:minerva/telegram/telegram_tools.dart';
import 'package:minerva/todos/todos.dart';
import 'package:minerva/tools/command_tools.dart';
import 'package:minerva/tools/history_tools.dart';
import 'package:minerva/tools/memory_tools.dart';
import 'package:minerva/tools/skill_tools.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/vault/vault_tools.dart';
import 'package:minerva/voice/voice_levels.dart';
import 'package:minerva/voice/voice_profile.dart';
import 'package:minerva/voice/voice_speakers.dart';
import 'package:minerva/voice/voice_tools.dart';
import 'package:minerva/webhooks/webhook_tools.dart';
import 'package:minerva/webhooks/webhooks.dart';
import 'package:minerva/workers/workers.dart';

const _annotationKeys = [
  'readOnlyHint',
  'destructiveHint',
  'idempotentHint',
  'openWorldHint',
];

/// Validates that a serialized MCP tool JSON object exposes an `annotations` map containing all
/// four behavioral hints as explicit booleans (never missing, null, int or string).
void validateToolAnnotationsJson(Map<String, Object?> toolJson) {
  final name = toolJson['name'] ?? '<unnamed>';
  final raw = toolJson['annotations'];
  if (raw is! Map) {
    throw TestFailure('tool "$name" is missing annotations object (got ${raw.runtimeType}: $raw)');
  }
  for (final key in _annotationKeys) {
    if (!raw.containsKey(key)) {
      throw TestFailure('tool "$name" is missing annotation "$key"');
    }
    final value = raw[key];
    if (value is! bool) {
      throw TestFailure('tool "$name" annotation "$key" must be bool (got ${value.runtimeType}: $value)');
    }
  }
  if (raw['readOnlyHint'] == true) {
    if (raw['destructiveHint'] != false) {
      throw TestFailure('tool "$name" is readOnlyHint=true so destructiveHint must be false');
    }
    if (raw['idempotentHint'] != true) {
      throw TestFailure('tool "$name" is readOnlyHint=true so idempotentHint must be true');
    }
  }
}

/// Sends a raw JSON-RPC POST to a Streamable HTTP MCP endpoint and decodes either JSON or SSE.
Future<({String? sessionId, Map<String, Object?>? body})> _rawMcpPost(
  Uri uri,
  Map<String, Object?> payload, {
  String? sessionId,
}) async {
  final client = HttpClient();
  try {
    final req = await client.postUrl(uri);
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/event-stream');
    if (sessionId != null) req.headers.set('mcp-session-id', sessionId);
    req.write(jsonEncode(payload));
    final res = await req.close();
    final raw = await utf8.decoder.bind(res).join();
    final sid = res.headers.value('mcp-session-id') ?? sessionId;
    if (res.statusCode >= 400) {
      throw StateError('HTTP ${res.statusCode} for ${payload['method']}: $raw');
    }
    if (raw.trim().isEmpty) return (sessionId: sid, body: null);
    final ct = res.headers.contentType?.mimeType ?? '';
    if (ct.contains('event-stream') || raw.trimLeft().startsWith('event:') || raw.trimLeft().startsWith('data:')) {
      final dataLines = [
        for (final line in const LineSplitter().convert(raw))
          if (line.startsWith('data:')) line.substring(5).trim(),
      ].where((l) => l.isNotEmpty).toList();
      if (dataLines.isEmpty) return (sessionId: sid, body: null);
      return (sessionId: sid, body: (jsonDecode(dataLines.last) as Map).cast<String, Object?>());
    }
    return (sessionId: sid, body: (jsonDecode(raw) as Map).cast<String, Object?>());
  } finally {
    client.close(force: true);
  }
}

Future<List<Map<String, Object?>>> _rawListTools(String url) async {
  final uri = Uri.parse(url);
  final init = await _rawMcpPost(uri, {
    'jsonrpc': '2.0',
    'id': 1,
    'method': 'initialize',
    'params': {
      'protocolVersion': '2025-11-25',
      'capabilities': <String, Object?>{},
      'clientInfo': {'name': 'raw-test', 'version': '1.0'},
    },
  });
  final sid = init.sessionId;
  await _rawMcpPost(
    uri,
    {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
    sessionId: sid,
  );
  final list = await _rawMcpPost(
    uri,
    {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
    sessionId: sid,
  );
  final result = list.body?['result'] as Map<String, Object?>;
  final tools = result['tools'] as List;
  return [for (final t in tools) (t as Map).cast<String, Object?>()];
}

Future<({
  List<McpTool> brain,
  List<McpTool> worker,
  List<McpTool> computer,
  void Function() close,
})> _buildAllToolsets(Directory tmp, HostOs os) async {
  final sub = Directory('${tmp.path}/${os.name}')..createSync(recursive: true);
  final store = Store.memory(sub.path);
  final vault = await Vault.open('${sub.path}/vault', keys: MemorySecrets());
  final mcp = ExternalMcp('${sub.path}/mcp_servers.json', fill: vault.substitute);
  final projects = Projects('${sub.path}/projects');
  final hostTools = [
    CommandTools(vault: vault, os: os),
    MemoryTools(store, readOnly: true),
    HistoryTools(store),
    SkillTools('${sub.path}/skills', readOnly: true),
    VaultTools(vault, worker: true),
    McpTools(mcp, readOnly: true),
    ProjectViews(store: store, projects: projects),
  ];
  final workers = Workers(
    store: store,
    hostTools: hostTools,
    projects: projects,
    notify: (_) {},
    phoneCallAvailable: () => true,
    os: os,
  );
  final brain = Assistant.brainTools([
    CommandTools(vault: vault, os: os),
    VaultTools(vault),
    McpTools(mcp),
    MemoryTools(store),
    HistoryTools(store),
    ContactTools(store: store, onPhone: () => false, phone: (_) async => null),
    SkillTools('${sub.path}/skills'),
    workers,
    Routines(store: store, notify: (_) {}, projects: projects, os: os),
    Todos(store: store, projects: projects),
    ProjectViews(store: store, projects: projects),
    WebhookTools(Webhooks(relay: 'wss://example.com', dir: '${sub.path}/webhooks', onWebhook: (_) {})),
    TelegramTools(Telegram(token: () => null, chatId: () => null, dir: '${sub.path}/telegram', onMessage: (_) {})),
    CameraTools(onPhone: () => false, phone: (_) async => null),
    VoiceTools(
      speakers: VoiceSpeakers('${sub.path}/voice_speakers.json', model: 'm'),
      levels: VoiceLevels(get: store.get, set: store.set),
      owner: VoiceProfile('${sub.path}/voice_profile.json', model: 'm'),
      knownTools: () => const {},
    ),
  ]);
  final worker = Workers.toolsFor(
    hostTools,
    const [],
    computer: false,
    allowComputerUse: true,
    allowNoUpdate: true,
    os: os,
  );
  final computer = Workers.toolsFor(
    hostTools,
    [ComputerTools(vault: vault), PhoneTools(phone: () => null)],
    computer: true,
    os: os,
  );
  return (brain: brain, worker: worker, computer: computer, close: store.close);
}

Future<DisplayController> _pumpDisplay(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final controller = DisplayController();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        backgroundColor: Colors.black,
        body: DisplayView(controller: controller),
      ),
    ),
  );
  return controller;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _tearDownDisplay(WidgetTester tester, DisplayController controller) async {
  await tester.pumpWidget(const SizedBox());
  controller.dispose();
}

void main() {
  HttpOverrides? prevOverrides;
  setUpAll(() {
    prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
  });
  tearDownAll(() => HttpOverrides.global = prevOverrides);

  test('validateToolAnnotationsJson rejects missing annotations, missing keys and non-boolean values', () {
    expect(
      () => validateToolAnnotationsJson({
        'name': 'valid',
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      }),
      returnsNormally,
    );
    expect(() => validateToolAnnotationsJson({'name': 'none'}), throwsA(isA<TestFailure>()));
    expect(() => validateToolAnnotationsJson({'name': 'empty', 'annotations': <String, Object?>{}}),
        throwsA(isA<TestFailure>()));
    for (final key in _annotationKeys) {
      final partial = <String, Object?>{
        'readOnlyHint': false,
        'destructiveHint': false,
        'idempotentHint': false,
        'openWorldHint': false,
      }..remove(key);
      expect(
        () => validateToolAnnotationsJson({'name': 'missing-$key', 'annotations': partial}),
        throwsA(isA<TestFailure>()),
        reason: 'missing $key',
      );
      for (final bad in <Object?>[null, 1, 0, 'true', 'false']) {
        final invalid = <String, Object?>{
          'readOnlyHint': false,
          'destructiveHint': false,
          'idempotentHint': false,
          'openWorldHint': false,
          key: bad,
        };
        expect(
          () => validateToolAnnotationsJson({'name': 'bad-$key-$bad', 'annotations': invalid}),
          throwsA(isA<TestFailure>()),
          reason: '$key=$bad',
        );
      }
    }
    expect(
      () => validateToolAnnotationsJson({
        'name': 'ro-destructive',
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': true,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      }),
      throwsA(isA<TestFailure>()),
    );
    expect(
      () => validateToolAnnotationsJson({
        'name': 'ro-non-idempotent',
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': false,
          'openWorldHint': false,
        },
      }),
      throwsA(isA<TestFailure>()),
    );
  });

  test('all 77 unique Minerva MCP tools emit four explicit boolean annotations over real tools/list', () async {
    final tmp = Directory.systemTemp.createTempSync('minerva-tool-annotations');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final uniqueNames = <String>{};
    for (final os in const [HostOs.macos, HostOs.linux, HostOs.windows]) {
      final sets = await _buildAllToolsets(tmp, os);
      addTearDown(sets.close);

      for (final spec in DisplayController.toolSpecs) {
        validateToolAnnotationsJson(spec.toJson());
      }

      final allToolLists = [
        sets.brain,
        sets.worker,
        sets.computer,
        const [DisplayMcpServer.loadTool, DisplayMcpServer.useTool],
      ];
      for (final list in allToolLists) {
        for (final t in list) {
          expect(t.annotations, isNotNull, reason: '${os.name}:${t.name}');
          validateToolAnnotationsJson({'name': t.name, 'annotations': t.annotations!.toJson()});
          uniqueNames.add(t.name);
        }
      }

      // Wire-level verification for macOS across every server mode (including loader mode).
      if (os == HostOs.macos) {
        final deferred = ToolCatalog.deferredOf(sets.brain);
        final servers = <String, DisplayMcpServer>{
          'brain': DisplayMcpServer(tools: sets.brain, handler: (_, _) => const ToolResult('ok')),
          'brain-loader': DisplayMcpServer(
            tools: sets.brain,
            handler: (_, _) => const ToolResult('ok'),
            deferred: deferred,
            loader: true,
          ),
          'worker': DisplayMcpServer(tools: sets.worker, handler: (_, _) => const ToolResult('ok')),
          'computer': DisplayMcpServer(tools: sets.computer, handler: (_, _) => const ToolResult('ok')),
        };
        final wireSeen = <String>{};
        for (final entry in servers.entries) {
          final server = entry.value;
          await server.start();
          addTearDown(server.stop);

          final client = McpClient(const Implementation(name: 'annotations-test', version: '1.0'));
          await client.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
          addTearDown(client.close);

          final listed = (await client.listTools()).tools;
          expect(listed.length, server.listed.length, reason: entry.key);
          for (final t in listed) {
            validateToolAnnotationsJson(t.toJson());
            wireSeen.add(t.name);
          }

          final rawTools = await _rawListTools(server.url);
          expect(rawTools.length, server.listed.length, reason: '${entry.key} raw JSON-RPC');
          for (final rawTool in rawTools) {
            validateToolAnnotationsJson(rawTool);
          }
        }
        expect(wireSeen, hasLength(77));
        expect(wireSeen, containsAll(['show', 'get_state', 'load_tools', 'use_tool', 'ask_user', 'routine_no_update', 'report_progress']));
      }
    }
    expect(uniqueNames, hasLength(77));
  });

  testWidgets('show renders a view over MCP and reports its components', (tester) async {
    final controller = await _pumpDisplay(tester);
    final server = (await tester.runAsync(() async {
      final s = DisplayMcpServer(
        tools: [
          for (final t in DisplayController.toolSpecs)
            McpTool(t.name, t.description, t.inputSchema, annotations: t.annotations),
        ],
        handler: (name, args) {
          final out = controller.callTool(name, args);
          return ToolResult(out, isError: out.startsWith('error:'));
        },
      );
      await s.start();
      return s;
    }))!;
    final client = (await tester.runAsync(() async {
      final c = McpClient(const Implementation(name: 'show-test', version: '1.0'));
      await c.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
      return c;
    }))!;

    try {
      final res = (await tester.runAsync(
        () => client.callTool(
          CallToolRequest(
            name: 'show',
            arguments: {
              'title': 'Resumen',
              'body': [
                {
                  'type': 'cards',
                  'items': [
                    {'title': 'Primero', 'body': 'Alpha'},
                    {'title': 'Segundo', 'body': 'Beta'},
                  ],
                },
                {
                  'type': 'buttons',
                  'items': ['Aceptar'],
                },
              ],
            },
          ),
        ),
      ))!;
      await _settle(tester);

      final text = res.content.whereType<TextContent>().map((c) => c.text).join();
      expect(res.isError, isFalse);
      expect(text, startsWith('ok: shown "Resumen"'));
      expect(text, contains('cards1 [1-2]'));
      expect(find.text('Resumen'), findsOneWidget);
      expect(find.text('Primero'), findsOneWidget);
      expect(find.text('Segundo'), findsOneWidget);
      expect(find.text('Aceptar'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.runAsync(() async {
        await client.close();
        await server.stop();
      });
      await _tearDownDisplay(tester, controller);
    }
  });

  testWidgets('get_state reports empty screen and live widget tree with ordinals over MCP', (tester) async {
    final controller = await _pumpDisplay(tester);
    final server = (await tester.runAsync(() async {
      final s = DisplayMcpServer(
        tools: [
          for (final t in DisplayController.toolSpecs)
            McpTool(t.name, t.description, t.inputSchema, annotations: t.annotations),
        ],
        handler: (name, args) {
          final out = controller.callTool(name, args);
          return ToolResult(out, isError: out.startsWith('error:'));
        },
      );
      await s.start();
      return s;
    }))!;
    final client = (await tester.runAsync(() async {
      final c = McpClient(const Implementation(name: 'get-state-test', version: '1.0'));
      await c.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
      return c;
    }))!;

    Future<String> callText(String name, Map<String, Object?> args) async {
      final res = (await tester.runAsync(
        () => client.callTool(CallToolRequest(name: name, arguments: args)),
      ))!;
      expect(res.isError, isFalse, reason: name);
      return res.content.whereType<TextContent>().map((c) => c.text).join();
    }

    try {
      final emptyState = await callText('get_state', const {});
      expect(emptyState, contains('display empty'));

      await callText('show', {
        'title': 'Opciones',
        'body': [
          {
            'type': 'cards',
            'items': [
              {'title': 'Cafe'},
              {'title': 'Te'},
            ],
          },
          {
            'type': 'chips',
            'items': ['Caliente'],
          },
        ],
      });
      await _settle(tester);

      final liveState = await callText('get_state', const {});
      expect(liveState, contains('view "Opciones"'));
      expect(liveState, contains('cards cards1'));
      expect(liveState, contains('[1] "Cafe"'));
      expect(liveState, contains('[2] "Te"'));
      expect(liveState, contains('[3] "Caliente"'));

      // Calling get_state again does not alter the current view.
      expect(await callText('get_state', const {}), contains('view "Opciones"'));
      expect(find.text('Opciones'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.runAsync(() async {
        await client.close();
        await server.stop();
      });
      await _tearDownDisplay(tester, controller);
    }
  });

  test('annotations do not alter concurrent tool execution, VoiceLevels or provider tool schemas', () async {
    final bothStarted = Completer<void>();
    final release = Completer<void>();
    var active = 0;
    const destructive = McpTool(
      'run_like',
      'Simulated destructive tool.',
      {'type': 'object', 'properties': {}},
      annotations: McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    );
    final server = DisplayMcpServer(
      tools: const [destructive],
      handler: (name, _) async {
        active++;
        if (active == 2 && !bothStarted.isCompleted) bothStarted.complete();
        await release.future;
        return ToolResult('done $name');
      },
    );
    await server.start();
    addTearDown(server.stop);

    final client = McpClient(const Implementation(name: 'parallel-test', version: '1.0'));
    await client.connect(StreamableHttpClientTransport(Uri.parse(server.url)));
    addTearDown(client.close);

    final f1 = client.callTool(const CallToolRequest(name: 'run_like', arguments: {}));
    final f2 = client.callTool(const CallToolRequest(name: 'run_like', arguments: {}));
    await bothStarted.future.timeout(const Duration(seconds: 5));
    release.complete();
    final results = await Future.wait([f1, f2]);
    expect(results.every((r) => !r.isError), isTrue);

    final kv = <String, String?>{};
    final levels = VoiceLevels(get: (k) => kv[k], set: (k, v) => kv[k] = v);
    expect(levels.allows(1, 'get_state'), isFalse);
    expect(levels.allows(2, 'show'), isTrue);
    expect(levels.allows(2, 'get_state'), isTrue);
    expect(levels.allows(2, 'run_command'), isFalse);
    expect(levels.allows(3, 'run_command'), isTrue);

    final omlxFn = (OmlxSession.toolDefinition(destructive)['function'] as Map).cast<String, Object?>();
    expect(omlxFn.containsKey('annotations'), isFalse);
    expect(omlxFn['name'], 'run_like');

    final geminiDecl = GeminiComputerSession.toolDeclaration(destructive);
    expect(geminiDecl.containsKey('annotations'), isFalse);
    expect(geminiDecl['name'], 'run_like');
  });
}
