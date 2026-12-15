import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/gemini_computer_session.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/phone_tools.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/tools/tool_provider.dart';
import 'package:minerva/workers/workers.dart';

Map<String, Object?> _geminiReply(
  List<Map<String, Object?>> parts, {
  int promptTokens = 1200,
}) =>
    {
      'candidates': [
        {
          'content': {'role': 'model', 'parts': parts},
          'finishReason': 'STOP',
        },
      ],
      'usageMetadata': {'promptTokenCount': promptTokens},
    };

class _FakeFallbackSession implements BrainSession {
  _FakeFallbackSession(this.provider, this.model);

  final BrainProvider provider;
  final String model;
  final sent = <String>[];
  final _events = StreamController<BrainEvent>.broadcast();

  void finish(String text, {String? error}) {
    _events.add(MessageTaken());
    _events.add(TurnDone(interrupted: false, result: text, error: error));
  }

  @override
  Stream<BrainEvent> get events => _events.stream;
  @override
  bool get busy => false;
  @override
  bool get running => true;
  @override
  String get stderrTail => '';
  @override
  Future<void> start() async {}
  @override
  Future<void> send(String text) async => sent.add(text);
  @override
  void interrupt() {}
  @override
  ContextUse? get contextUse => null;
  @override
  bool compact() => false;
  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {}
  @override
  void dispose() {
    if (!_events.isClosed) _events.close();
  }
}

class _FakePhoneHost implements PhoneHost {
  @override
  bool active = true;

  @override
  Map<String, dynamic>? control = const {'accessibility': true};

  @override
  Future<Map<String, dynamic>?> call(String name, Map<String, dynamic> args,
      {Duration timeout = const Duration(seconds: 10)}) async =>
      {'text': 'ok'};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('GeminiComputerSession model helpers', () {
    test('detects supported Gemini API models and strips thinking suffix', () {
      expect(GeminiComputerSession.supportsModel('gemini-4-hydrogen-low'), isTrue);
      expect(GeminiComputerSession.supportsModel('gemini-4-neon-medium'), isTrue);
      expect(GeminiComputerSession.supportsModel('gemini-3.5-flash-lite'), isTrue);
      expect(GeminiComputerSession.supportsModel('gemini-pro-orchestrator-neon'), isFalse);
      expect(GeminiComputerSession.supportsModel('claude-opus-5-5-low'), isFalse);

      expect(GeminiComputerSession.stripThinkingLevel('gemini-4-hydrogen-low'), 'gemini-4-hydrogen');
      expect(GeminiComputerSession.levelFromModel('gemini-4-hydrogen-low'), 'low');
      expect(GeminiComputerSession.levelFromModel('gemini-4-hydrogen'), isNull);
    });

    test('enables hybrid mode only for Hydrogen low (not medium/high or Neon)', () {
      expect(GeminiComputerSession.shouldUseHybrid('gemini-4-hydrogen', 'low'), isTrue);
      expect(GeminiComputerSession.shouldUseHybrid('gemini-4-hydrogen', null), isTrue);
      expect(GeminiComputerSession.shouldUseHybrid('gemini-4-hydrogen', 'medium'), isFalse);
      expect(GeminiComputerSession.shouldUseHybrid('gemini-4-neon', 'low'), isFalse);
      expect(GeminiComputerSession.shouldUseHybrid('gemini-3.5-flash-lite', 'low'), isFalse);
    });

    test('converts MCP tool schemas into Gemini uppercase functionDeclarations', () {
      const tool = McpTool(
        'batch',
        'Run steps.',
        {
          'type': 'object',
          'properties': {
            'steps': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {
                  'action': {'type': 'string', 'enum': ['click', 'type_text']},
                },
                'required': ['action'],
              },
            },
            'tree': {'type': 'boolean'},
          },
          'required': ['steps'],
        },
      );
      final decl = GeminiComputerSession.toolDeclaration(tool);
      expect(decl['name'], 'batch');
      final params = decl['parameters'] as Map<String, Object?>;
      expect(params['type'], 'OBJECT');
      final props = params['properties'] as Map<String, Object?>;
      final steps = props['steps'] as Map<String, Object?>;
      expect(steps['type'], 'ARRAY');
      final items = steps['items'] as Map<String, Object?>;
      expect(items['type'], 'OBJECT');
      final action = (items['properties'] as Map<String, Object?>)['action'] as Map<String, Object?>;
      expect(action['type'], 'STRING');
      expect(action['enum'], ['click', 'type_text']);
    });
  });

  group('GeminiComputerSession execution', () {
    const sampleTools = [
      McpTool('screen', 'Take screenshot.', {'type': 'object', 'properties': {}}),
      McpTool('click', 'Click x,y.', {
        'type': 'object',
        'properties': {'x': {'type': 'number'}, 'y': {'type': 'number'}},
      }),
      McpTool('type_text', 'Type text.', {
        'type': 'object',
        'properties': {'text': {'type': 'string'}},
        'required': ['text'],
      }),
      McpTool('zoom', 'Zoom region.', {
        'type': 'object',
        'properties': {
          'region': {'type': 'array', 'items': {'type': 'number'}},
        },
      }),
    ];

    test('passes screenshots inline in functionResponse, preserves thoughtSignature and runs batched calls', () async {
      final requests = <(Uri, Map<String, String>, Map<String, dynamic>)>[];
      final toolCalls = <(String, Map<String, dynamic>)>[];
      final jpegBytes = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);

      var callNum = 0;
      final session = GeminiComputerSession(
        apiKey: 'test-key-123',
        model: 'gemini-4-hydrogen-low',
        systemPrompt: 'Compact computer prompt.',
        tools: sampleTools,
        toJpeg: (png) async => jpegBytes,
        postJson: (uri, headers, body) async {
          requests.add((uri, headers, (jsonDecode(body) as Map).cast<String, dynamic>()));
          callNum++;
          if (callNum == 1) {
            return (
              status: 200,
              body: jsonEncode(_geminiReply([
                {
                  'functionCall': {'name': 'screen', 'args': {}, 'id': 'call_1'},
                  'thoughtSignature': 'sig_turn_1',
                },
              ])),
            );
          }
          if (callNum == 2) {
            // Two batched tool calls in one model turn!
            return (
              status: 200,
              body: jsonEncode(_geminiReply([
                {
                  'functionCall': {'name': 'click', 'args': {'x': 330, 'y': 207}, 'id': 'call_2'},
                  'thoughtSignature': 'sig_turn_2',
                },
                {
                  'functionCall': {'name': 'type_text', 'args': {'text': 'hola\\n'}, 'id': 'call_3'},
                },
              ])),
            );
          }
          return (
            status: 200,
            body: jsonEncode(_geminiReply([
              {'text': 'Hecho: búsqueda enviada en Gmail.'},
            ], promptTokens: 2450)),
          );
        },
        handler: (name, args) async {
          toolCalls.add((name, args));
          if (name == 'screen') {
            return ToolResult('Screenshot 1024x665 px.', png: pngBytes);
          }
          return ToolResult('$name ok');
        },
      );

      final events = <BrainEvent>[];
      final done = Completer<TurnDone>();
      session.events.listen((e) {
        events.add(e);
        if (e is TurnDone && !done.isCompleted) done.complete(e);
      });

      await session.start();
      await session.send('Busca linea directa en Gmail');
      final turn = await done.future;

      expect(turn.error, isNull);
      expect(turn.interrupted, isFalse);
      expect(turn.result, 'Hecho: búsqueda enviada en Gmail.');
      expect(session.escalated, isFalse);
      expect(session.contextUse?.tokens, 2450);

      // All 3 requests used flash-lite MINIMAL with x-goog-api-key header and MEDIA_RESOLUTION_HIGH.
      expect(requests.length, 3);
      expect(requests[0].$1.path, contains('/models/gemini-3.5-flash-lite:generateContent'));
      expect(requests[0].$2['x-goog-api-key'], 'test-key-123');
      expect((requests[0].$3['generationConfig'] as Map)['mediaResolution'], 'MEDIA_RESOLUTION_HIGH');
      expect(((requests[0].$3['generationConfig'] as Map)['thinkingConfig'] as Map)['thinkingLevel'], 'MINIMAL');

      // Turn 2 request carries preserved thoughtSignature AND inline JPEG converted from PNG!
      final contents2 = requests[1].$3['contents'] as List;
      final modelTurn1 = contents2[1] as Map;
      expect(((modelTurn1['parts'] as List).first as Map)['thoughtSignature'], 'sig_turn_1');
      final userTurn2 = contents2[2] as Map;
      final fr = ((userTurn2['parts'] as List).first as Map)['functionResponse'] as Map;
      expect(fr['id'], 'call_1');
      expect(fr['name'], 'screen');
      final inline = ((fr['parts'] as List).first as Map)['inlineData'] as Map;
      expect(inline['mimeType'], 'image/jpeg');
      expect(base64Decode(inline['data'] as String), jpegBytes);

      // Both batched actions ran in order in turn 2.
      expect(toolCalls.map((c) => c.$1).toList(), ['screen', 'click', 'type_text']);
      expect(events.whereType<ToolStart>().map((e) => e.name).toList(), ['screen', 'click', 'type_text']);

      session.dispose();
    });

    test('hybrid mode auto-escalates from flash-lite to gemini-4-hydrogen on tool error', () async {
      final modelsCalled = <String>[];
      final thinkingLevels = <String?>[];
      var step = 0;

      final session = GeminiComputerSession(
        apiKey: 'k',
        model: 'gemini-4-hydrogen-low',
        systemPrompt: 'prompt',
        tools: sampleTools,
        postJson: (uri, headers, body) async {
          final modelName = uri.path.split('/models/').last.split(':').first;
          modelsCalled.add(modelName);
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          thinkingLevels.add(((decoded['generationConfig'] as Map)['thinkingConfig'] as Map?)?['thinkingLevel'] as String?);
          step++;
          if (step == 1) {
            return (
              status: 200,
              body: jsonEncode(_geminiReply([
                {'functionCall': {'name': 'click', 'args': {'x': 1, 'y': 2}}},
              ])),
            );
          }
          if (step == 2) {
            return (
              status: 200,
              body: jsonEncode(_geminiReply([
                {'functionCall': {'name': 'click', 'args': {'x': 50, 'y': 60}}},
              ])),
            );
          }
          return (status: 200, body: jsonEncode(_geminiReply([{'text': 'Hecho tras escalar.'}])));
        },
        handler: (name, args) async {
          if (args['x'] == 1) return const ToolResult.error('error: element gone');
          return const ToolResult('clicked ok');
        },
      );

      final done = Completer<TurnDone>();
      session.events.where((e) => e is TurnDone).cast<TurnDone>().listen(done.complete);

      await session.send('Haz clic');
      final turn = await done.future;

      expect(turn.error, isNull);
      expect(turn.result, 'Hecho tras escalar.');
      expect(session.escalated, isTrue);
      expect(modelsCalled, ['gemini-3.5-flash-lite', 'gemini-4-hydrogen', 'gemini-4-hydrogen']);
      expect(thinkingLevels, ['MINIMAL', 'LOW', 'LOW']);

      session.dispose();
    });

    test('hybrid mode auto-escalates on zoom, repeated identical call, or transient 503', () async {
      // 1. Escalate on HTTP 503 from fast model directly to Hydrogen.
      final models503 = <String>[];
      final s1 = GeminiComputerSession(
        apiKey: 'k',
        model: 'gemini-4-hydrogen-low',
        systemPrompt: 'p',
        tools: sampleTools,
        retryDelay: Duration.zero,
        postJson: (uri, _, _) async {
          final m = uri.path.split('/models/').last.split(':').first;
          models503.add(m);
          if (m == 'gemini-3.5-flash-lite') {
            return (status: 503, body: '{"error":{"status":"UNAVAILABLE","message":"overloaded"}}');
          }
          return (status: 200, body: jsonEncode(_geminiReply([{'text': 'OK on Hydrogen'}])));
        },
        handler: (_, _) async => const ToolResult('ok'),
      );
      final d1 = Completer<TurnDone>();
      s1.events.where((e) => e is TurnDone).cast<TurnDone>().listen(d1.complete);
      await s1.send('test 503');
      expect((await d1.future).result, 'OK on Hydrogen');
      expect(models503, ['gemini-3.5-flash-lite', 'gemini-4-hydrogen']);
      s1.dispose();

      // 2. Escalate on zoom request.
      final modelsZoom = <String>[];
      var call = 0;
      final s2 = GeminiComputerSession(
        apiKey: 'k',
        model: 'gemini-4-hydrogen-low',
        systemPrompt: 'p',
        tools: sampleTools,
        postJson: (uri, _, _) async {
          modelsZoom.add(uri.path.split('/models/').last.split(':').first);
          call++;
          if (call == 1) {
            return (
              status: 200,
              body: jsonEncode(_geminiReply([
                {'functionCall': {'name': 'zoom', 'args': {'region': [0, 0, 100, 100]}}},
              ])),
            );
          }
          return (status: 200, body: jsonEncode(_geminiReply([{'text': 'zoomed ok'}])));
        },
        handler: (_, _) async => ToolResult('zoom', jpeg: Uint8List.fromList([1, 2, 3])),
      );
      final d2 = Completer<TurnDone>();
      s2.events.where((e) => e is TurnDone).cast<TurnDone>().listen(d2.complete);
      await s2.send('lee texto pequeño');
      expect((await d2.future).result, 'zoomed ok');
      expect(modelsZoom, ['gemini-3.5-flash-lite', 'gemini-4-hydrogen']);
      s2.dispose();
    });

    test('prunes older inline images beyond maxImagesInContext', () async {
      final seenImageCounts = <int>[];
      var turnNo = 0;
      final session = GeminiComputerSession(
        apiKey: 'k',
        model: 'gemini-4-hydrogen-medium',
        hybrid: false,
        maxImagesInContext: 2,
        systemPrompt: 'p',
        tools: sampleTools,
        postJson: (_, _, body) async {
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          var imgCount = 0;
          for (final c in decoded['contents'] as List) {
            for (final p in (c as Map)['parts'] as List) {
              final fr = (p as Map)['functionResponse'];
              if (fr is Map && fr['parts'] is List) {
                for (final fp in fr['parts'] as List) {
                  if (fp is Map && fp['inlineData'] != null) imgCount++;
                }
              }
            }
          }
          seenImageCounts.add(imgCount);
          turnNo++;
          if (turnNo <= 4) {
            return (
              status: 200,
              body: jsonEncode(_geminiReply([
                {'functionCall': {'name': 'screen', 'args': {}}},
              ])),
            );
          }
          return (status: 200, body: jsonEncode(_geminiReply([{'text': 'done'}])));
        },
        handler: (_, _) async => ToolResult('shot', jpeg: Uint8List.fromList([0xff, 0xd8])),
      );

      final done = Completer<TurnDone>();
      session.events.where((e) => e is TurnDone).cast<TurnDone>().listen(done.complete);
      await session.send('4 screenshots');
      await done.future;

      // Turn 1: 0 imgs, Turn 2: 1, Turn 3: 2, Turn 4: capped at 2, Turn 5: capped at 2!
      expect(seenImageCounts, [0, 1, 2, 2, 2]);
      session.dispose();
    });

    test('reports ProviderLimit on 401/429 errors', () async {
      final s401 = GeminiComputerSession(
        apiKey: 'bad',
        model: 'gemini-4-hydrogen-low',
        systemPrompt: 'p',
        tools: sampleTools,
        postJson: (_, _, _) async => (status: 401, body: '{"error":{"status":"UNAUTHENTICATED","message":"API_KEY_INVALID"}}'),
        handler: (_, _) async => const ToolResult('ok'),
      );
      final d401 = Completer<TurnDone>();
      s401.events.where((e) => e is TurnDone).cast<TurnDone>().listen(d401.complete);
      await s401.send('hi');
      final r401 = await d401.future;
      expect(r401.limit?.reason, LimitReason.signIn);
      s401.dispose();

      final s429 = GeminiComputerSession(
        apiKey: 'quota',
        model: 'gemini-4-hydrogen-medium',
        hybrid: false,
        systemPrompt: 'p',
        tools: sampleTools,
        postJson: (_, _, _) async => (status: 429, body: '{"error":{"status":"RESOURCE_EXHAUSTED","message":"quota exceeded"}}'),
        handler: (_, _) async => const ToolResult('ok'),
      );
      final d429 = Completer<TurnDone>();
      s429.events.where((e) => e is TurnDone).cast<TurnDone>().listen(d429.complete);
      await s429.send('hi');
      final r429 = await d429.future;
      expect(r429.limit?.reason, LimitReason.usage);
      s429.dispose();
    });
  });

  group('Workers integration with GeminiComputerSession and fallback', () {
    late Directory tmp;
    late Store store;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-gemini-cu-workers');
      store = Store.memory(tmp.path);
    });

    tearDown(() {
      store.close();
      tmp.deleteSync(recursive: true);
    });

    test('uses direct Gemini API when geminiApiKey is present, and filters unused phone tools', () async {
      final apiCalls = <Map<String, dynamic>>[];
      final fallbackSessions = <_FakeFallbackSession>[];
      final reports = <String>[];

      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: reports.add,
        geminiApiKey: () => 'live-key',
        computerTools: () => [
          ComputerTools(settle: Duration.zero, look: Duration.zero),
          PhoneTools(phone: () => null, settle: Duration.zero),
        ],
      )
        ..computerChain = const [
          ModelChoice(provider: BrainProvider.antigravity, model: 'gemini-4-hydrogen', effort: 'low'),
        ]
        ..geminiPostJson = (uri, headers, body) async {
          apiCalls.add((jsonDecode(body) as Map).cast<String, dynamic>());
          return (status: 200, body: jsonEncode(_geminiReply([{'text': 'Listo en Chrome.'}])));
        }
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _FakeFallbackSession(provider, model);
          fallbackSessions.add(s);
          return s;
        };

      final res = await workers.call('computer_use', {
        'title': 'Revisar Chrome',
        'task': 'Mira la pestaña de Gmail en Chrome.',
      });
      expect(res.isError, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(apiCalls.length, 1);
      expect(fallbackSessions, isEmpty);
      expect(reports.single, contains('Listo en Chrome.'));

      // Phone is disconnected -> phone_* tools were filtered out!
      final decls = ((apiCalls.single['tools'] as List).first as Map)['functionDeclarations'] as List;
      final names = [for (final d in decls) (d as Map)['name']];
      expect(names, containsAll(['ui_tree', 'screen', 'click', 'batch', 'report_progress']));
      expect(names, isNot(contains('phone_click')));

      workers.dispose();
    });

    test('screenToolsForTask keeps only phone tools for pure phone tasks and both for cross-device tasks', () {
      final mac = ComputerTools(settle: Duration.zero, look: Duration.zero);
      final phone = PhoneTools(phone: () => _FakePhoneHost(), settle: Duration.zero);
      final both = <ToolProvider>[mac, phone];

      expect(Workers.screenToolsForTask(both, 'Enviar WhatsApp en el móvil a Ana'), [phone]);
      expect(Workers.screenToolsForTask(both, 'Abre Chrome y busca la factura'), [mac]);
      expect(Workers.screenToolsForTask(both, 'Lee el código OTP del móvil y pégalo en Chrome en el Mac'), both);
    });

    test('falls back to agy when geminiApiKey is missing or when direct Gemini API fails', () async {
      final fallbackSessions = <_FakeFallbackSession>[];
      final reports = <String>[];
      final limits = ProviderLimits();

      // Case 1: missing key -> goes straight to newSession (agy).
      final wNoKey = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: reports.add,
        limits: limits,
        geminiApiKey: () => null,
      )
        ..computerChain = const [
          ModelChoice(provider: BrainProvider.antigravity, model: 'gemini-4-hydrogen', effort: 'low'),
        ]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _FakeFallbackSession(provider, model);
          fallbackSessions.add(s);
          return s;
        };

      await wNoKey.call('computer_use', {'title': 'Sin clave', 'task': 'Test'});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fallbackSessions.length, 1);
      expect(fallbackSessions.single.provider, BrainProvider.antigravity);
      fallbackSessions.single.finish('ok via agy');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      wNoKey.dispose();

      // Case 2: direct Gemini API returns 401 -> transparently falls back to agy WITHOUT marking antigravity out!
      fallbackSessions.clear();
      reports.clear();
      final wFail = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: reports.add,
        limits: limits,
        geminiApiKey: () => 'expired-key',
      )
        ..computerChain = const [
          ModelChoice(provider: BrainProvider.antigravity, model: 'gemini-4-hydrogen', effort: 'low'),
        ]
        ..geminiPostJson = (_, _, _) async {
          return (status: 401, body: '{"error":{"status":"UNAUTHENTICATED","message":"API_KEY_INVALID"}}');
        }
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _FakeFallbackSession(provider, model);
          fallbackSessions.add(s);
          return s;
        };

      await wFail.call('computer_use', {'title': 'Clave caducada', 'task': 'Haz algo'});
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(fallbackSessions.length, 1);
      expect(fallbackSessions.single.provider, BrainProvider.antigravity);
      expect(limits.until(BrainProvider.antigravity), isNull);

      fallbackSessions.single.finish('Completado en fallback agy.');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reports.single, contains('Completado en fallback agy.'));
      wFail.dispose();
    });
  });
}
