import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/tools/command_tools.dart';
import 'package:minerva/tools/memory_tools.dart';
import 'package:minerva/tools/tool_provider.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/vault/vault_tools.dart';
import 'package:minerva/webhooks/filter.dart';
import 'package:minerva/webhooks/signing.dart';
import 'package:minerva/webhooks/webhook_tools.dart';
import 'package:minerva/webhooks/webhooks.dart';
import 'package:minerva/workers/workers.dart';

String _mode(String path) => Process.runSync('/usr/bin/stat', ['-f', '%Lp', path]).stdout.toString().trim();

class _FakeSession implements BrainSession {
  _FakeSession(this.systemPrompt, this.mcpUrl);

  final String systemPrompt;
  final String mcpUrl;
  final sent = <String>[];
  final _events = StreamController<BrainEvent>.broadcast();

  Future<T> _client<T>(Future<T> Function(McpClient c) use) async {
    final client = McpClient(
      const Implementation(name: 'test', version: '1'),
      options: const McpClientOptions(protocol: McpProtocol.stable),
    );
    await client.connect(StreamableHttpClientTransport(Uri.parse(mcpUrl)));
    try {
      return await use(client);
    } finally {
      await client.close();
    }
  }

  Future<({String text, bool error})> call(String name, [Map<String, dynamic> args = const {}]) async {
    final r = await _client((c) => c.callTool(CallToolRequest(name: name, arguments: args)));
    return (
      text: r.content.whereType<TextContent>().map((t) => t.text).join(),
      error: r.isError,
    );
  }

  Future<List<String>> tools() => _client((c) async => [for (final t in (await c.listTools()).tools) t.name]);

  void finish(String report) {
    _events.add(MessageTaken());
    _events.add(TurnDone(interrupted: false, result: report));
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
  void dispose() {}
}

class _FakeScreen extends ToolProvider {
  @override
  List<McpTool> get tools => const [McpTool('click', 'Click.', {'type': 'object', 'properties': {}})];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async => ToolResult('$name ok');
}

Future<String> _githubSig(String secret, String body) async {
  final mac = await Hmac.sha256().calculateMac(utf8.encode(body), secretKey: SecretKey(utf8.encode(secret)));
  final hex = [for (final b in mac.bytes) b.toRadixString(16).padLeft(2, '0')].join();
  return 'sha256=$hex';
}

void main() {
  group('WebhookFilter RFC 6901 and operators', () {
    test('resolves RFC 6901 JSON Pointers accurately including escaping and array bounds', () {
      final doc = {
        'type': 'email.received',
        'data': {
          'a/b': 'slash',
          'm~n': 'tilde',
          '~1': 'literal-tilde-one',
          'items': [
            {'id': 10},
            {'id': 20},
          ],
          'nullVal': null,
        },
        '': 'empty-key',
      };

      expect(WebhookFilter.resolvePointer(doc, ''), (true, doc));
      expect(WebhookFilter.resolvePointer(doc, '/'), (true, 'empty-key'));
      expect(WebhookFilter.resolvePointer(doc, '/type'), (true, 'email.received'));
      expect(WebhookFilter.resolvePointer(doc, '/data/a~1b'), (true, 'slash'));
      expect(WebhookFilter.resolvePointer(doc, '/data/m~0n'), (true, 'tilde'));
      // ~01 unescapes in one pass to ~1 (not /): does not match 'a/b'.
      expect(WebhookFilter.resolvePointer(doc, '/data/~01'), (true, 'literal-tilde-one'));
      expect(WebhookFilter.resolvePointer(doc, '/data/items/0/id'), (true, 10));
      expect(WebhookFilter.resolvePointer(doc, '/data/items/1/id'), (true, 20));
      // Leading zero array index rejected per RFC 6901.
      expect(WebhookFilter.resolvePointer(doc, '/data/items/01/id'), (false, null));
      expect(WebhookFilter.resolvePointer(doc, '/data/items/2'), (false, null));
      expect(WebhookFilter.resolvePointer(doc, '/data/items/-'), (false, null));
      expect(WebhookFilter.resolvePointer(doc, '/data/missing'), (false, null));
      expect(WebhookFilter.resolvePointer(doc, '/data/nullVal'), (true, null));

      expect(WebhookFilter.validPointer('type'), isFalse);
      expect(WebhookFilter.validPointer('/a~2b'), isFalse);
      expect(WebhookFilter.validPointer('/a~'), isFalse);
    });

    test('supports all operators, shorthand strings, and map aliases', () {
      final doc = {
        'type': 'email.received',
        'count': 3,
        'ok': true,
        'empty': null,
        'data': {
          'from': 'alerts@github.com',
          'tags': ['prod', 'urgent'],
          'meta': {'a': 1, 'b': [2]},
        },
      };

      final (fEq, e1) = WebhookFilter.parse('/type == email.received');
      expect(e1, isNull);
      expect(fEq!.evaluate(doc).matched, isTrue);
      expect(fEq.evaluate({'type': 'email.sent'}).matched, isFalse);

      final (fInt, _) = WebhookFilter.parse('/count == 3');
      expect(fInt!.evaluate(doc).matched, isTrue);

      final (fBool, _) = WebhookFilter.parse('/ok == true');
      expect(fBool!.evaluate(doc).matched, isTrue);

      final (fNeqVal, _) = WebhookFilter.parse('/type != bounce');
      expect(fNeqVal!.evaluate(doc).matched, isTrue);
      expect(fNeqVal.evaluate({}).matched, isTrue);

      // neq with null requires the pointer to exist and be non-null.
      final (fNeqNull, _) = WebhookFilter.parse('/data/from != null');
      expect(fNeqNull!.evaluate(doc).matched, isTrue);
      expect(fNeqNull.evaluate({'data': {'from': null}}).matched, isFalse);
      expect(fNeqNull.evaluate({'data': {}}).matched, isFalse);

      final (fRegex, _) = WebhookFilter.parse(r'/data/from ~= @github\.com$');
      expect(fRegex!.evaluate(doc).matched, isTrue);
      expect(fRegex.evaluate({'data': {'from': 'x@example.com'}}).matched, isFalse);
      expect(fRegex.evaluate({'data': {'from': {'nested': 1}}}).matched, isFalse);

      final (fNotRegex, _) = WebhookFilter.parse(r'/data/from !~= noreply@');
      expect(fNotRegex!.evaluate(doc).matched, isTrue);
      expect(fNotRegex.evaluate({'data': {'from': 'noreply@github.com'}}).matched, isFalse);
      expect(fNotRegex.evaluate({}).matched, isTrue);

      final (fContainsStr, _) = WebhookFilter.parse({'pointer': '/data/from', 'contains': 'github'});
      expect(fContainsStr!.evaluate(doc).matched, isTrue);

      final (fContainsList, _) = WebhookFilter.parse({'pointer': '/data/tags', 'op': 'contains', 'value': 'urgent'});
      expect(fContainsList!.evaluate(doc).matched, isTrue);
      expect(fContainsList.evaluate({'data': {'tags': ['dev']}}).matched, isFalse);

      final (fIn, _) = WebhookFilter.parse({
        'pointer': '/type',
        'in': ['email.received', 'email.replied'],
      });
      expect(fIn!.evaluate(doc).matched, isTrue);
      expect(fIn.evaluate({'type': 'email.bounced'}).matched, isFalse);

      final (fExistsTrue, _) = WebhookFilter.parse({'pointer': '/empty', 'exists': true});
      expect(fExistsTrue!.evaluate(doc).matched, isTrue);

      final (fExistsFalse, _) = WebhookFilter.parse({'pointer': '/data/missing', 'op': 'exists', 'value': false});
      expect(fExistsFalse!.evaluate(doc).matched, isTrue);
      expect(fExistsFalse.evaluate({'data': {'missing': 1}}).matched, isFalse);

      // Deep equality on nested maps/lists.
      final (fDeep, _) = WebhookFilter.parse({
        'pointer': '/data/meta',
        'equals': {'a': 1, 'b': [2]},
      });
      expect(fDeep!.evaluate(doc).matched, isTrue);
    });

    test('rejects invalid pointers, unknown ops, bad regexes, missing values and oversized lists', () {
      expect(WebhookFilter.parse('no-slash == 1').$2, isNotNull);
      expect(WebhookFilter.parse('/a~2b == 1').$2, isNotNull);
      expect(WebhookFilter.parse({'pointer': '/a', 'op': 'gt', 'value': 1}).$2, isNotNull);
      expect(WebhookFilter.parse({'pointer': '/a', 'op': 'regex', 'value': '['}).$2, isNotNull);
      expect(WebhookFilter.parse({'pointer': '/a', 'op': 'eq'}).$2, isNotNull);
      expect(WebhookFilter.parse({'pointer': '/a', 'op': 'in', 'value': 'not-a-list'}).$2, isNotNull);
      expect(WebhookFilter.parse({'pointer': '/a', 'op': 'exists', 'value': 'yes'}).$2, isNotNull);
      expect(WebhookFilter.parseList(List.filled(33, '/a == 1')).$2, isNotNull);
      expect(WebhookFilter.evaluateAll([WebhookFilter.parse('/a == 1').$1!], {'body': 'not-json'}).passed, isFalse);
      expect(
        WebhookFilter.evaluateAll([WebhookFilter.parse('/a == 1').$1!], {'body': '{}', 'base64': true}).passed,
        isFalse,
      );
    });
  });

  group('Direct-to-project webhooks, filters, and test action', () {
    late Directory tmp;
    late Directory projDir;
    late Projects projects;
    late Webhooks hooks;
    late WebhookTools tools;
    late List<Map<String, dynamic>> brainEvents;
    late List<({String title, String task, String cwd, String origin})> workerStarts;
    late int enrichCalls;
    bool throwWorker = false;
    String? vaultSecret;
    late SignatureCheck signatures;

    // Svix test vector matching webhooks_test.dart
    final svixEv = {
      'headers': {
        'Svix-Id': ['msg_p5jXN8AQM9LWM0D4loKWxJek'],
        'Svix-Timestamp': ['1614265330'],
        'Svix-Signature': [
          'v1,bm9ldHUjKzFob2VudXRob2VodWUzMjRvdWVvdW9ldQo= v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=',
        ],
      },
      'body': '{"test": 2432232314}',
    };
    const svixSecret = 'whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw';
    final svixAt = DateTime.fromMillisecondsSinceEpoch(1614265330 * 1000);

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-webhook-filter-test');
      Directory('${tmp.path}/projects/acme').createSync(recursive: true);
      projDir = Directory('${tmp.path}/projects/acme');
      File('${projDir.path}/README.md').writeAsStringSync('# Acme\nSupport tracker.');
      projects = Projects('${tmp.path}/projects', home: tmp.path);
      brainEvents = [];
      workerStarts = [];
      enrichCalls = 0;
      throwWorker = false;
      vaultSecret = null;
      signatures = SignatureCheck(now: () => svixAt.add(const Duration(minutes: 2)));
      hooks = Webhooks(
        relay: 'wss://minerva.example',
        dir: '${tmp.path}/webhooks',
        onWebhook: brainEvents.add,
        enrich: (ev) async {
          enrichCalls++;
        },
        secretOf: (ref) => ref == 'hook.secret' ? vaultSecret : null,
        signatures: signatures,
        projects: projects,
        startProjectWorker: (title, task, {required cwd, required origin}) async {
          if (throwWorker) throw StateError('provider offline');
          workerStarts.add((title: title, task: task, cwd: cwd, origin: origin));
          return 42;
        },
      )..url = 'https://abc.minerva.example/';
      tools = WebhookTools(hooks);
    });

    tearDown(() {
      hooks.dispose();
      tmp.deleteSync(recursive: true);
    });

    void sendRaw(String name, Map<String, dynamic> ev) =>
        hooks.receiveLine(jsonEncode({'t': 'webhook', 'webhook': name, 'method': 'POST', 'path': '/', ...ev}));

    test('persists project and filters in registry and clears them via update', () async {
      final res = await tools.call('webhook', {
        'action': 'create',
        'name': 'inbox',
        'description': 'Route urgent mail to acme',
        'project': 'acme',
        'filters': ['/type == email.received', {'pointer': '/data/priority', 'op': 'eq', 'value': 'high'}],
      });
      expect(res.isError, isFalse, reason: res.text);
      expect(res.text, contains('worker in project acme'));

      final reloaded = Webhooks(
        relay: 'wss://minerva.example',
        dir: '${tmp.path}/webhooks',
        onWebhook: (_) {},
        projects: projects,
      )..loadRegistry();
      final h = reloaded['inbox']!;
      expect(h.project, 'acme');
      expect(h.filters, hasLength(2));
      expect(h.filters[0].pointer, '/type');
      expect(h.filters[1].pointer, '/data/priority');

      final cleared = await tools.call('webhook', {
        'action': 'update',
        'name': 'inbox',
        'project': '',
        'filters': [],
      });
      expect(cleared.isError, isFalse, reason: cleared.text);
      expect(hooks['inbox']!.project, isNull);
      expect(hooks['inbox']!.filters, isEmpty);
    });

    test('checks signature before filters, drops non-matching at 0 tokens to filtered.jsonl, and routes matches to project worker',
        () async {
      vaultSecret = 'my-hmac-secret';
      await tools.call('webhook', {
        'action': 'create',
        'name': 'github',
        'description': 'Handle bug labeled issues',
        'project': 'acme',
        'filters': ['/action == opened', {'pointer': '/labels', 'contains': 'bug'}],
        'signing_scheme': 'hmac-sha256',
        'signing_secret': 'hook.secret',
      });

      // 1) Unsigned/bad signature is rejected BEFORE filter evaluation or filtered.jsonl logging.
      sendRaw('github', {'body': '{"action":"closed"}'});
      await hooks.settled;
      expect(enrichCalls, 0);
      expect(workerStarts, isEmpty);
      expect(hooks.filteredCount('github'), 0);
      expect(File(hooks.filteredLogPath).existsSync(), isFalse);

      // 2) Valid signature, filter mismatch -> dropped before enrich, logged with mode 0600.
      const dropBody = '{"action":"closed","labels":["bug"]}';
      sendRaw('github', {
        'headers': {
          'X-Hub-Signature-256': [await _githubSig(vaultSecret!, dropBody)],
        },
        'body': dropBody,
      });
      await hooks.settled;
      expect(enrichCalls, 0);
      expect(workerStarts, isEmpty);
      expect(brainEvents, isEmpty);
      expect(hooks.filteredCount('github'), 1);
      final logFile = File(hooks.filteredLogPath);
      expect(logFile.existsSync(), isTrue);
      expect(_mode(logFile.path), '600');
      final entry = jsonDecode(logFile.readAsLinesSync().single) as Map<String, dynamic>;
      expect(entry['webhook'], 'github');
      expect(entry['reason'], contains('/action == "opened"'));
      expect((await tools.call('webhook_list', {})).text, contains('filtered: 1'));

      // 3) Valid signature, all filters match -> enrich runs and launches project worker directly.
      const okBody = '{"action":"opened","labels":["bug","triaged"]}';
      sendRaw('github', {
        'headers': {
          'X-Hub-Signature-256': [await _githubSig(vaultSecret!, okBody)],
        },
        'body': okBody,
      });
      await hooks.settled;
      expect(enrichCalls, 1);
      expect(brainEvents, isEmpty);
      expect(workerStarts, hasLength(1));
      final w = workerStarts.single;
      expect(w.title, 'Webhook github');
      expect(w.origin, 'webhook github');
      expect(w.cwd, projDir.path);
      expect(w.task, contains('[webhook github] a request from the internet'));
      expect(w.task, contains('Webhook for: Handle bug labeled issues'));
      expect(w.task, contains('<<<request '));
      expect(w.task, contains('this worker cannot change memories, credentials, routines, webhooks or use computer_use'));
    });

    test('falls back to voice brain with project_error when project is missing or worker fails to start', () async {
      await tools.call('webhook', {
        'action': 'create',
        'name': 'alerts',
        'project': 'acme',
      });

      // Case A: project directory removed after webhook creation.
      projDir.deleteSync(recursive: true);
      sendRaw('alerts', {'body': '{"hello":1}'});
      await hooks.settled;
      expect(workerStarts, isEmpty);
      expect(brainEvents, hasLength(1));
      expect(brainEvents.single['project_error'], 'its project acme is gone');
      expect(Webhooks.describe(brainEvents.single), contains('Note: its project acme is gone, so it comes to you instead.'));

      // Case B: project exists, startProjectWorker throws.
      projDir.createSync(recursive: true);
      throwWorker = true;
      sendRaw('alerts', {'body': '{"hello":2}'});
      await hooks.settled;
      expect(brainEvents, hasLength(2));
      expect(Webhooks.describe(brainEvents.last), contains('its worker in project acme did not start'));
    });

    test('webhook test action validates dry-run without polluting replay cache and supports dispatch: true', () async {
      vaultSecret = svixSecret;
      await tools.call('webhook', {
        'action': 'create',
        'name': 'resend',
        'project': 'acme',
        'filters': ['/test == 2432232314'],
        'signing_scheme': 'svix',
        'signing_secret': 'hook.secret',
      });

      // Dry-run failing filter (no signature headers).
      final dryFail = await tools.call('webhook', {
        'action': 'test',
        'name': 'resend',
        'body': '{"test": 99}',
      });
      expect(dryFail.isError, isFalse, reason: dryFail.text);
      expect(dryFail.text, contains('Filter FAIL'));
      expect(dryFail.text, contains('Result: DROPPED at 0 tokens'));
      expect(hooks.filteredCount('resend'), 0);
      expect(workerStarts, isEmpty);

      // Dry-run passing with real Svix signature headers does NOT record replay.
      final dryPass = await tools.call('webhook', {
        'action': 'test',
        'name': 'resend',
        'body': svixEv['body'],
        'headers': svixEv['headers'],
      });
      expect(dryPass.isError, isFalse, reason: dryPass.text);
      expect(dryPass.text, contains('Signature: OK (svix'));
      expect(dryPass.text, contains('Filter PASS'));
      expect(dryPass.text, contains('Target: project acme (restricted worker)'));
      expect(dryPass.text, contains('Result: MATCHED (dry-run'));
      expect(workerStarts, isEmpty);
      expect(enrichCalls, 0);

      // Live delivery with the exact same Svix ID still succeeds after dry-run!
      sendRaw('resend', svixEv);
      await hooks.settled;
      expect(workerStarts, hasLength(1));
      expect(enrichCalls, 1);

      // dispatch: true with wrong filter drops and logs to filtered.jsonl.
      final disDrop = await tools.call('webhook', {
        'action': 'test',
        'name': 'resend',
        'body': '{"test": 1}',
        'dispatch': true,
      });
      expect(disDrop.text, contains('Result: DROPPED at 0 tokens'));
      expect(hooks.filteredCount('resend'), 1);

      // dispatch: true with matching unsigned payload when unsigned webhook launches worker.
      await tools.call('webhook', {'action': 'create', 'name': 'deploy', 'project': 'acme'});
      final disOk = await tools.call('webhook', {
        'action': 'test',
        'name': 'deploy',
        'body': '{"ref":"main"}',
        'dispatch': true,
      });
      expect(disOk.text, contains('Result: MATCHED -> started worker 42 in project acme'));
      expect(workerStarts, hasLength(2));
    });
  });

  group('Webhook worker security boundaries', () {
    late Directory tmp;
    late Directory projDir;
    late Store store;
    late Vault vault;
    late Workers workers;
    late List<_FakeSession> sessions;
    late List<String> notes;
    late String hooksFile;
    late String webhookSecretFile;
    late String webhookCertFile;
    late String inboxFile;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('minerva-webhook-worker-sec');
      store = Store.memory(tmp.path);
      projDir = Directory('${tmp.path}/projects/site')..createSync(recursive: true);
      File('${projDir.path}/README.md').writeAsStringSync('# Site');
      File('${projDir.path}/notes.txt').writeAsStringSync('hello project');

      // Protected files inside store.dir
      File('${store.dir}/minerva.db').writeAsStringSync('sqlite-bytes');
      Directory('${store.dir}/skills/demo').createSync(recursive: true);
      File('${store.dir}/skills/demo/SKILL.md').writeAsStringSync('skill');
      hooksFile = '${store.dir}/webhooks/${'hooks.'}json';
      webhookSecretFile = '${store.dir}/webhooks/secret';
      webhookCertFile = '${store.dir}/webhooks/certs/cert.pem';
      inboxFile = '${store.dir}/webhooks/inbox/req1.json';
      File(hooksFile)
        ..createSync(recursive: true)
        ..writeAsStringSync('{"webhooks":[]}');
      File(webhookSecretFile).writeAsStringSync('super-webhook-secret');
      File(webhookCertFile)
        ..createSync(recursive: true)
        ..writeAsStringSync('cert-data');
      File(inboxFile)
        ..createSync(recursive: true)
        ..writeAsStringSync('{"payload":"ok"}');

      vault = await Vault.open('${store.dir}/vault', keys: FileSecrets('${store.dir}/secrets'));
      await vault.save('github', 'Token', [const VaultField('token', 'ghp_123456')]);

      final protect = [
        '${store.dir}/minerva.db',
        '${store.dir}/vault',
        '${store.dir}/secrets',
        hooksFile,
        webhookSecretFile,
        webhookCertFile,
      ];

      sessions = [];
      notes = [];
      workers = Workers(
        store: store,
        hostTools: [
          CommandTools(home: tmp.path, vault: vault, protect: protect),
          MemoryTools(store, readOnly: true),
          VaultTools(vault, worker: true, home: tmp.path, protect: protect),
        ],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
        scrub: vault.scrubResult,
        computerTools: () => [_FakeScreen()],
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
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
          final s = _FakeSession(systemPrompt, mcpUrl);
          sessions.add(s);
          return s;
        };
    });

    tearDown(() {
      workers.dispose();
      store.close();
      tmp.deleteSync(recursive: true);
    });

    Future<void> told(int n) async {
      for (var i = 0; i < 400 && notes.length < n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(notes, hasLength(n));
    }

    Future<void> checkWebhookWorkerRestrictions(_FakeSession s) async {
      final listed = await s.tools();
      expect(listed, containsAll(['vault_list', 'search_memories', 'read_file', 'write_file', 'run_command']));
      expect(listed, isNot(contains('vault_save')));
      expect(listed, isNot(contains('vault_delete')));
      expect(listed, isNot(contains('vault_restore')));
      expect(listed, isNot(contains('remember')));
      expect(listed, isNot(contains('forget_memory')));
      expect(listed, isNot(contains('save_skill')));
      expect(listed, isNot(contains('delete_skill')));
      expect(listed, isNot(contains('routine')));
      expect(listed, isNot(contains('webhook')));
      expect(listed, isNot(contains('computer_use')));

      await expectLater(
        s.call('vault_save', {'name': 'evil', 'field': 'token', 'value': '123'}),
        throwsA(isA<McpError>()),
      );
      await expectLater(
        s.call('computer_use', {'title': 'Screen', 'task': 'Open app'}),
        throwsA(isA<McpError>()),
      );

      // Refuses reading/writing/running commands targeting minerva.db, skills, vault, and webhook keys/certs.
      for (final target in [
        '${store.dir}/minerva.db',
        '${store.dir}/skills/demo/SKILL.md',
        '${store.dir}/vault/vault.bin',
        hooksFile,
        webhookSecretFile,
        webhookCertFile,
      ]) {
        final rd = await s.call('read_file', {'path': target});
        expect(rd.error, isTrue, reason: 'read_file should refuse $target');
        final wr = await s.call('write_file', {'path': target, 'content': 'pwn'});
        expect(wr.error, isTrue, reason: 'write_file should refuse $target');
      }
      final cmdDb = await s.call('run_command', {'command': 'ls ${store.dir}/minerva.db'});
      expect(cmdDb.error, isTrue);
      final cmdRelDb = await s.call('run_command', {'command': 'cat minerva.db', 'cwd': store.dir});
      expect(cmdRelDb.error, isTrue);

      // Still allows project files and reading webhook inbox payloads.
      final okProj = await s.call('read_file', {'path': '${projDir.path}/notes.txt'});
      expect(okProj.error, isFalse, reason: okProj.text);
      expect(okProj.text, contains('hello project'));

      final okInbox = await s.call('read_file', {'path': inboxFile});
      expect(okInbox.error, isFalse, reason: okInbox.text);
      expect(okInbox.text, contains('payload'));
    }

    test('direct webhook worker enforces full restrictions and keeps them on resume', () async {
      final wid = await workers.start(
        'Webhook github',
        'Process incoming webhook',
        cwd: projDir.path,
        origin: 'webhook github',
        allowComputerUse: false,
        webhook: true,
      );
      final s1 = sessions.single;
      expect(s1.systemPrompt, contains('started by an internet webhook'));
      expect(store.db.select('SELECT kind FROM workers WHERE id = ?', [wid]).single['kind'], 'webhook');

      await checkWebhookWorkerRestrictions(s1);

      s1.finish('Processed webhook.');
      await told(1);

      // Even if resumed later, a webhook worker never regains vault_save or computer_use.
      final resumed = await workers.call('message_worker', {'id': wid, 'text': 'Check again'});
      expect(resumed.isError, isFalse, reason: resumed.text);
      final s2 = sessions.last;
      await checkWebhookWorkerRestrictions(s2);
    });

    test('worker started or resumed during a webhook brain turn gets kind=webhook restrictions', () async {
      final started = await workers.call('start_worker', {
        'title': 'From webhook turn',
        'task': 'Inspect site',
        'project': 'site',
        Workers.allowComputerKey: false,
        Workers.webhookKey: true,
      });
      expect(started.isError, isFalse, reason: started.text);
      final s1 = sessions.single;
      await checkWebhookWorkerRestrictions(s1);
      s1.finish('Done.');
      await told(1);

      // A previously normal finished worker resumed from a webhook turn also gets webhook restrictions for that turn.
      final normalStart = await workers.call('start_worker', {'title': 'Normal', 'task': 'Normal task'});
      expect(normalStart.isError, isFalse, reason: normalStart.text);
      final normalSession = sessions.last;
      expect(await normalSession.tools(), containsAll(['vault_save', 'computer_use']));
      normalSession.finish('Finished normal task.');
      await told(2);

      final resumedFromWebhook = await workers.call('message_worker', {
        'id': 2,
        'text': 'Handle webhook data',
        Workers.allowComputerKey: false,
        Workers.webhookKey: true,
      });
      expect(resumedFromWebhook.isError, isFalse, reason: resumedFromWebhook.text);
      await checkWebhookWorkerRestrictions(sessions.last);
    });
  });
}
