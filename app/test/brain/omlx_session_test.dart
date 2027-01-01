import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/brain/omlx_session.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/tools/tool_provider.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/workers/workers.dart';

class _EchoTool extends ToolProvider {
  _EchoTool(this.onCall);
  final Future<ToolResult> Function(String name, Map<String, dynamic> args) onCall;

  @override
  List<McpTool> get tools => const [
        McpTool(
          'get_weather',
          'Get weather for a city.',
          {
            'type': 'object',
            'properties': {
              'city': {'type': 'string'},
            },
            'required': ['city'],
          },
        ),
      ];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) => onCall(name, args);
}

Stream<String> _sse(List<String> lines) => Stream<String>.fromIterable([
      for (final l in lines) '$l\n\n',
    ]);

Future<void> _waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for condition after ${timeout.inMilliseconds}ms');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('OmlxConfig', () {
    test('normalizes base URLs cleanly', () {
      expect(OmlxConfig.normalizeBaseUrl('http://127.0.0.1:8000'), 'http://127.0.0.1:8000/v1');
      expect(OmlxConfig.normalizeBaseUrl('http://127.0.0.1:8000/'), 'http://127.0.0.1:8000/v1');
      expect(OmlxConfig.normalizeBaseUrl('http://127.0.0.1:8000/v1/'), 'http://127.0.0.1:8000/v1');
      expect(OmlxConfig.normalizeBaseUrl('http://localhost:9000/custom/v1/'), 'http://localhost:9000/custom/v1');
      expect(OmlxConfig.normalizeBaseUrl('   '), OmlxConfig.defaultBaseUrl);
    });

    test('resolves priority: vault > store > file > env, and returns null when unconfigured', () async {
      final tmp = Directory.systemTemp.createTempSync('minerva-omlx-cfg');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = Store.memory(tmp.path);
      addTearDown(store.close);
      final vault = await Vault.open('${tmp.path}/vault', keys: MemorySecrets());
      final cfgFile = '${tmp.path}/omlx.json';

      expect(OmlxConfig.resolve(vault: vault, store: store, configPath: cfgFile, env: const {}), isNull);

      final envOnly = OmlxConfig.resolve(
        vault: vault,
        store: store,
        configPath: cfgFile,
        env: const {'OMLX_BASE_URL': 'http://env-host:8001', 'OMLX_API_KEY': 'env-key'},
      )!;
      expect(envOnly.baseUrl, 'http://env-host:8001/v1');
      expect(envOnly.apiKey, 'env-key');

      File(cfgFile).writeAsStringSync(jsonEncode({'base_url': 'http://file-host:8002/v1', 'api_key': 'file-key'}));
      final fromFile = OmlxConfig.resolve(
        vault: vault,
        store: store,
        configPath: cfgFile,
        env: const {'OMLX_BASE_URL': 'http://env-host:8001', 'OMLX_API_KEY': 'env-key'},
      )!;
      expect(fromFile.baseUrl, 'http://file-host:8002/v1');
      expect(fromFile.apiKey, 'file-key');

      store.set(OmlxConfig.storeBaseUrlKey, 'http://store-host:8003');
      final fromStore = OmlxConfig.resolve(vault: vault, store: store, configPath: cfgFile, env: const {})!;
      expect(fromStore.baseUrl, 'http://store-host:8003/v1');
      expect(fromStore.apiKey, 'file-key');

      await vault.save('omlx', 'test', const [
        VaultField('base_url', 'http://vault-host:8004/v1', secret: false),
        VaultField('api_key', 'vault-key', secret: true),
      ]);
      final fromVault = OmlxConfig.resolve(vault: vault, store: store, configPath: cfgFile, env: const {})!;
      expect(fromVault.baseUrl, 'http://vault-host:8004/v1');
      expect(fromVault.apiKey, 'vault-key');
    });

    test('listModels sends Bearer token and parses model ids', () async {
      final cfg = OmlxConfig(baseUrl: 'http://127.0.0.1:8000', apiKey: 'test-token');
      Uri? seenUri;
      Map<String, String>? seenHeaders;
      final catalog = await OmlxSession.listModels(
        cfg,
        getJson: (uri, headers) async {
          seenUri = uri;
          seenHeaders = headers;
          return (
            status: 200,
            body: jsonEncode({
              'object': 'list',
              'data': [
                {'id': 'Muse-Glimmer-1.5-30B-oQ4e'},
                {'id': 'Other-Model'},
              ],
            }),
          );
        },
      );
      expect(seenUri, Uri.parse('http://127.0.0.1:8000/v1/models'));
      expect(seenHeaders?['Authorization'], 'Bearer test-token');
      expect(catalog?.provider, BrainProvider.omlx);
      expect(catalog?.version, '127.0.0.1:8000');
      expect([for (final m in catalog!.all) m.value], ['Muse-Glimmer-1.5-30B-oQ4e', 'Other-Model']);

      final failed = await OmlxSession.listModels(cfg, getJson: (_, _) async => (status: 401, body: 'unauthorized'));
      expect(failed, isNull);
    });
  });

  group('OmlxSession', () {
    final cfg = OmlxConfig(baseUrl: 'http://127.0.0.1:8000/v1', apiKey: 'secret-key');

    test('streams TextDelta, filters reasoning_content, ignores keepalives, tracks context usage', () async {
      final sentBodies = <Map<String, dynamic>>[];
      final s = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'Be concise.',
        describe: true,
        getJson: (_, _) async => (
          status: 200,
          body: jsonEncode({
            'data': [
              {'id': defaultOmlxModelId},
            ],
          }),
        ),
        streamPost: (uri, headers, body) async {
          expect(uri, Uri.parse('http://127.0.0.1:8000/v1/chat/completions'));
          expect(headers['Authorization'], 'Bearer secret-key');
          sentBodies.add((jsonDecode(body) as Map).cast<String, dynamic>());
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              ': keep-alive',
              'data: {"id":"1","choices":[]}',
              'data: {"id":"1","choices":[{"index":0,"delta":{}}]}',
              'data: {"id":"1","choices":[{"index":0,"delta":{"reasoning_content":"hidden thought"}}]}',
              'data: {"id":"1","choices":[{"index":0,"delta":{"content":"Hola "}}]}',
              'data: {"id":"1","choices":[{"index":0,"delta":{"content":"mundo"}}]}',
              'data: {"id":"1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
              'data: {"id":"1","choices":[],"usage":{"prompt_tokens":512,"completion_tokens":20}}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(s.dispose);

      final events = <BrainEvent>[];
      s.events.listen(events.add);
      await s.start();
      final doneFuture = s.events.where((e) => e is TurnDone).cast<TurnDone>().first;
      await s.send('Di hola');
      await doneFuture.timeout(const Duration(seconds: 2));

      final described = events.whereType<Described>().single;
      expect(described.catalog?.find(defaultOmlxModelId), isNotNull);
      final deltas = events.whereType<TextDelta>().map((e) => e.text).toList();
      expect(deltas, ['Hola ', 'mundo']);
      expect(deltas.join(), isNot(contains('hidden thought')));
      final done = events.whereType<TurnDone>().single;
      expect(done.error, isNull);
      expect(done.result, 'Hola mundo');
      expect(s.contextUse?.tokens, 512);
      expect(sentBodies.single.containsKey('max_tokens'), isFalse);
      expect(sentBodies.single['stream'], isTrue);
      expect(sentBodies.single['stream_options'], {'include_usage': true});
    });

    test('supports non-streaming JSON fallback and rejects empty length-truncated responses', () async {
      var call = 0;
      final s = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        streamPost: (_, _, _) async {
          call++;
          if (call == 1) {
            return (
              status: 200,
              errorBody: null,
              chunks: Stream.value(jsonEncode({
                'choices': [
                  {
                    'message': {'role': 'assistant', 'content': 'OMLX_OK', 'reasoning_content': 'ignored'},
                    'finish_reason': 'stop',
                  },
                ],
                'usage': {'prompt_tokens': 128},
              })),
            );
          }
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"delta":{"reasoning_content":"cut off"}}]}',
              'data: {"choices":[{"delta":{},"finish_reason":"length"}]}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(s.dispose);

      final doneEvents = <TurnDone>[];
      s.events.where((e) => e is TurnDone).cast<TurnDone>().listen(doneEvents.add);

      await s.send('first');
      await _waitUntil(() => doneEvents.isNotEmpty);
      expect(doneEvents.first.error, isNull);
      expect(doneEvents.first.result, 'OMLX_OK');
      expect(s.contextUse?.tokens, 128);

      await s.send('second');
      await _waitUntil(() => doneEvents.length >= 2);
      expect(doneEvents.last.error, contains('max length'));
    });

    test('assembles chunked tool_calls, executes tools, normalizes empty args, and handles invalid JSON args', () async {
      final bodies = <Map<String, dynamic>>[];
      final callsMade = <(String, Map<String, dynamic>)>[];
      var step = 0;

      final s = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'Use tools.',
        tools: const [
          McpTool(
            'get_weather',
            'Weather.',
            {
              'type': 'object',
              'properties': {
                'city': {'type': 'string'},
              },
            },
          ),
          McpTool('ping', 'Ping.', {'type': 'object', 'properties': {}}),
        ],
        handler: (name, args) async {
          callsMade.add((name, args));
          if (name == 'get_weather') return ToolResult('22C in ${args['city']}');
          return const ToolResult('pong');
        },
        streamPost: (_, _, body) async {
          bodies.add((jsonDecode(body) as Map).cast<String, dynamic>());
          step++;
          if (step == 1) {
            return (
              status: 200,
              errorBody: null,
              chunks: _sse([
                'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"get_weather","arguments":"{\\"ci"}}]}}]}',
                'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ty\\":\\"Madrid\\"}"}}]}}]}',
                'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"c2","type":"function","function":{"name":"ping","arguments":""}}]}}]}',
                'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":2,"id":"c3","type":"function","function":{"name":"get_weather","arguments":"{bad"}}]}}]}',
                'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
                'data: [DONE]',
              ]),
            );
          }
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"index":0,"delta":{"content":"Madrid is 22C."},"finish_reason":"stop"}]}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(s.dispose);

      final events = <BrainEvent>[];
      s.events.listen(events.add);
      await s.send('Weather in Madrid?');
      await _waitUntil(() => events.any((e) => e is TurnDone));

      expect(events.whereType<ToolStart>().map((e) => e.name).toList(), ['get_weather', 'ping', 'get_weather']);
      expect(events.whereType<ToolInput>().map((e) => e.partialJson), contains('{"city":"Madrid"}'));
      expect(callsMade, hasLength(2));
      expect(callsMade[0].$1, 'get_weather');
      expect(callsMade[0].$2, {'city': 'Madrid'});
      expect(callsMade[1].$1, 'ping');
      expect(callsMade[1].$2, isEmpty);
      final done = events.whereType<TurnDone>().single;
      expect(done.error, isNull);
      expect(done.result, 'Madrid is 22C.');

      // Verify assistant.tool_calls arguments were normalized to valid JSON object strings.
      final secondMsgs = (bodies[1]['messages'] as List).cast<Map<String, dynamic>>();
      final assistantMsg = secondMsgs.firstWhere((m) => m['role'] == 'assistant');
      final tcs = (assistantMsg['tool_calls'] as List).cast<Map<String, dynamic>>();
      expect(tcs[0]['function']['arguments'], '{"city":"Madrid"}');
      expect(tcs[1]['function']['arguments'], '{}');
      expect(tcs[2]['function']['arguments'], '{}');

      final toolMsgs = secondMsgs.where((m) => m['role'] == 'tool').toList();
      expect(toolMsgs[0]['content'], '22C in Madrid');
      expect(toolMsgs[1]['content'], 'pong');
      expect(toolMsgs[2]['content'], contains('invalid JSON arguments'));
    });

    test('attaches image tool results and prunes old images beyond maxImagesInContext', () async {
      final seenRequests = <Map<String, dynamic>>[];
      var step = 0;
      final fakeImg = Uint8List.fromList([1, 2, 3, 4]);

      final s = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        maxImagesInContext: 1,
        tools: const [McpTool('shot', 'Take shot.', {'type': 'object', 'properties': {}})],
        handler: (_, _) async => ToolResult('captured', jpeg: fakeImg),
        streamPost: (_, _, body) async {
          seenRequests.add((jsonDecode(body) as Map).cast<String, dynamic>());
          step++;
          if (step <= 2) {
            return (
              status: 200,
              errorBody: null,
              chunks: _sse([
                'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"s$step","type":"function","function":{"name":"shot","arguments":"{}"}}]}}]}',
                'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
                'data: [DONE]',
              ]),
            );
          }
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"index":0,"delta":{"content":"done"},"finish_reason":"stop"}]}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(s.dispose);

      final done = s.events.where((e) => e is TurnDone).first;
      await s.send('look twice');
      await done;

      final thirdMsgs = (seenRequests[2]['messages'] as List).cast<Map<String, dynamic>>();
      final imgMsgs = thirdMsgs.where((m) => m['role'] == 'user' && m['content'] is List).toList();
      expect(imgMsgs, hasLength(2));
      final firstParts = (imgMsgs[0]['content'] as List).cast<Map>();
      final secondParts = (imgMsgs[1]['content'] as List).cast<Map>();
      expect(firstParts.any((p) => p['type'] == 'image_url'), isFalse);
      expect(secondParts.any((p) => p['type'] == 'image_url'), isTrue);
    });

    test('maps 401/429 to ProviderLimit, retries 503 once, supports interrupt, and persists session history', () async {
      final tmp = Directory.systemTemp.createTempSync('minerva-omlx-hist');
      addTearDown(() => tmp.deleteSync(recursive: true));

      // 401 -> signIn
      final s401 = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        streamPost: (_, _, _) async => (status: 401, chunks: const Stream<String>.empty(), errorBody: '{"error":"bad key"}'),
      );
      addTearDown(s401.dispose);
      final done401 = s401.events.where((e) => e is TurnDone).cast<TurnDone>().first;
      await s401.send('hi');
      expect((await done401).limit?.reason, LimitReason.signIn);

      // 429 -> usage
      final s429 = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        streamPost: (_, _, _) async => (status: 429, chunks: const Stream<String>.empty(), errorBody: 'rate limit'),
      );
      addTearDown(s429.dispose);
      final done429 = s429.events.where((e) => e is TurnDone).cast<TurnDone>().first;
      await s429.send('hi');
      expect((await done429).limit?.reason, LimitReason.usage);

      // 503 retry -> succeeds
      var attempts = 0;
      final s503 = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        sessionsDir: tmp.path,
        retryDelay: const Duration(milliseconds: 10),
        onSessionId: (_) {},
        streamPost: (_, _, _) async {
          attempts++;
          if (attempts == 1) return (status: 503, chunks: const Stream<String>.empty(), errorBody: 'loading');
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"index":0,"delta":{"content":"recovered"},"finish_reason":"stop"}]}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(s503.dispose);
      final done503 = s503.events.where((e) => e is TurnDone).cast<TurnDone>().first;
      await s503.send('remember 42');
      expect((await done503).result, 'recovered');
      expect(attempts, 2);

      // Reload persisted history into a fresh session with the same sessionId.
      List<dynamic>? reloadedMsgs;
      final resumed = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'new sys',
        sessionId: s503.sessionId,
        sessionsDir: tmp.path,
        streamPost: (_, _, body) async {
          reloadedMsgs = (jsonDecode(body) as Map)['messages'] as List;
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"index":0,"delta":{"content":"42"},"finish_reason":"stop"}]}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(resumed.dispose);
      final doneResumed = resumed.events.where((e) => e is TurnDone).cast<TurnDone>().first;
      await resumed.send('what number?');
      expect((await doneResumed).result, '42');
      expect(reloadedMsgs!.map((m) => (m as Map)['role']).toList(), ['system', 'user', 'assistant', 'user']);
      expect((reloadedMsgs!.first as Map)['content'], 'new sys');

      // Interrupt mid-stream
      final ctrl = StreamController<String>();
      final sInt = OmlxSession(
        config: cfg,
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        streamPost: (_, _, _) async => (status: 200, errorBody: null, chunks: ctrl.stream),
      );
      addTearDown(sInt.dispose);
      final doneInt = sInt.events.where((e) => e is TurnDone).cast<TurnDone>().first;
      await sInt.send('slow');
      await _waitUntil(() => ctrl.hasListener);
      sInt.interrupt();
      ctrl.add('data: {"choices":[{"delta":{"content":"partial"}}]}\n\n');
      expect((await doneInt).interrupted, isTrue);
      await ctrl.close();
    });

    test('Workers supports provider omlx, muse alias, tool execution, rejection of Claude models, and resume', () async {
      final tmp = Directory.systemTemp.createTempSync('minerva-omlx-worker');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = Store.memory(tmp.path);
      addTearDown(store.close);
      final notes = <String>[];
      final modelCalls = <Map<String, dynamic>>[];

      final w = Workers(
        store: store,
        hostTools: [_EchoTool((_, args) async => ToolResult('Sunny 24C in ${args['city']}'))],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
        omlxConfig: () => cfg,
        catalog: (p) => p == BrainProvider.omlx
            ? ModelCatalog.omlx(version: '127.0.0.1:8000', models: const [defaultOmlxModelId])
            : null,
      )..omlxStreamPost = (_, _, body) async {
          final req = (jsonDecode(body) as Map).cast<String, dynamic>();
          modelCalls.add(req);
          final msgs = (req['messages'] as List).cast<Map>();
          if (modelCalls.length == 1) {
            return (
              status: 200,
              errorBody: null,
              chunks: _sse([
                'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"w1","type":"function","function":{"name":"get_weather","arguments":"{\\"city\\":\\"Sevilla\\"}"}}]}}]}',
                'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
                'data: [DONE]',
              ]),
            );
          }
          if (msgs.last['role'] == 'tool') {
            return (
              status: 200,
              errorBody: null,
              chunks: _sse([
                'data: {"choices":[{"index":0,"delta":{"content":"Hecho: ${msgs.last['content']}"},"finish_reason":"stop"}]}',
                'data: [DONE]',
              ]),
            );
          }
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"index":0,"delta":{"content":"Seguimiento completado."},"finish_reason":"stop"}]}',
              'data: [DONE]',
            ]),
          );
        };
      addTearDown(w.dispose);

      // Reject Claude model on oMLX provider.
      final bad = await w.call('start_worker', {'title': 't', 'task': 'x', 'provider': 'omlx', 'model': 'opus'});
      expect(bad.isError, isTrue);
      expect(bad.text, contains('unknown oMLX model'));

      // Start worker with alias "muse".
      final started = await w.call('start_worker', {'title': 'Tiempo', 'task': 'Mira Sevilla', 'model': 'muse'});
      expect(started.isError, isFalse);
      expect(started.text, contains(defaultOmlxModelId));
      await _waitUntil(() => notes.isNotEmpty);
      expect(notes.single, contains('Sunny 24C in Sevilla'));
      expect(modelCalls.first['model'], defaultOmlxModelId);
      final systemMsg = ((modelCalls.first['messages'] as List).first as Map)['content'] as String;
      expect(systemMsg, isNot(contains('null')));

      // Resume finished worker via message_worker.
      final resumed = await w.call('message_worker', {'id': 1, 'text': 'Gracias, añade resumen'});
      expect(resumed.isError, isFalse);
      await _waitUntil(() => notes.length >= 2);
      expect(notes, hasLength(2));
      expect(notes.last, contains('Seguimiento completado.'));
      final resumeMsgs = (modelCalls.last['messages'] as List).cast<Map>();
      expect(resumeMsgs.any((m) => m['role'] == 'tool' && '${m['content']}'.contains('Sevilla')), isTrue);
    });

    test('forkFromSessionId clones completed turns, trims trailing incomplete tool_calls, and isolates writes', () async {
      final tmp = Directory.systemTemp.createTempSync('minerva-omlx-fork');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final srcFile = File('${tmp.path}/omlx-src.json')
        ..writeAsStringSync(jsonEncode([
          {'role': 'user', 'content': 'Remember ORANGE-77'},
          {'role': 'assistant', 'content': 'Saved ORANGE-77.'},
          {'role': 'user', 'content': 'Run slow tool'},
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': 'tc-1',
                'type': 'function',
                'function': {'name': 'slow', 'arguments': '{}'},
              },
            ],
          },
        ]));

      final seenMessages = <List<Map>>[];
      String? newId;
      final forked = OmlxSession(
        config: OmlxConfig(baseUrl: 'http://127.0.0.1:8000/v1', apiKey: 'k'),
        model: defaultOmlxModelId,
        systemPrompt: 'sys',
        sessionsDir: tmp.path,
        forkFromSessionId: 'omlx-src',
        onSessionId: (id) => newId = id,
        streamPost: (uri, headers, body) async {
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          seenMessages.add((decoded['messages'] as List).cast<Map>());
          return (
            status: 200,
            errorBody: null,
            chunks: _sse([
              'data: {"choices":[{"index":0,"delta":{"content":"ORANGE-77"},"finish_reason":"stop"}]}',
              'data: [DONE]',
            ]),
          );
        },
      );
      addTearDown(forked.dispose);

      await forked.start();
      expect(newId, isNotNull);
      expect(newId, isNot('omlx-src'));
      expect(forked.currentSessionId, newId);
      final done = forked.events.firstWhere((e) => e is TurnDone);
      await forked.send('What was the code?');
      await done;

      final sent = seenMessages.single;
      // Contains the completed ORANGE-77 turn, NOT the incomplete tool_calls turn.
      expect(sent.any((m) => '${m['content']}'.contains('ORANGE-77')), isTrue);
      expect(sent.any((m) => m['tool_calls'] != null), isFalse);

      // Source file remains unchanged while forked file has the new turn.
      final srcDecoded = jsonDecode(srcFile.readAsStringSync()) as List;
      expect(srcDecoded, hasLength(4));
      final forkedDecoded = jsonDecode(File('${tmp.path}/$newId.json').readAsStringSync()) as List;
      expect(forkedDecoded.any((m) => '${(m as Map)['content']}'.contains('What was the code?')), isTrue);
    });

  });
}
