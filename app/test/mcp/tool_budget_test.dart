import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/camera/camera_tools.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/contacts/contact_tools.dart';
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

/// Bytes of [t] as Antigravity keeps it (its `<tool>.json`): compact JSON of name, description and
/// the schema the brain gets.
int _size(McpTool t) => utf8
    .encode(jsonEncode({
      'name': t.name,
      'description': t.description,
      'parameters': DisplayMcpServer.portableSchema(t.inputSchema),
    }))
    .length;

void main() {
  late Directory tmp;
  late List<McpTool> brain;
  late List<McpTool> worker;
  late List<McpTool> computer;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('minerva-tool-budget');
    final store = Store.memory(tmp.path);
    final vault = await Vault.open('${tmp.path}/vault', keys: MemorySecrets());
    final mcp = ExternalMcp('${tmp.path}/mcp_servers.json', fill: vault.substitute);
    final projects = Projects('${tmp.path}/projects');
    final hostTools = [
      CommandTools(vault: vault),
      MemoryTools(store, readOnly: true),
      HistoryTools(store),
      SkillTools('${tmp.path}/skills', readOnly: true),
      VaultTools(vault, worker: true),
      McpTools(mcp, readOnly: true),
      ProjectViews(store: store, projects: projects),
    ];
    final workers = Workers(store: store, hostTools: hostTools, projects: projects, notify: (_) {}, phoneCallAvailable: () => true);
    brain = Assistant.brainTools([
      CommandTools(vault: vault),
      VaultTools(vault),
      McpTools(mcp),
      MemoryTools(store),
      HistoryTools(store),
      ContactTools(store: store, onPhone: () => false, phone: (_) async => null),
      SkillTools('${tmp.path}/skills'),
      workers,
      Routines(store: store, notify: (_) {}, projects: projects),
      Todos(store: store, projects: projects),
      ProjectViews(store: store, projects: projects),
      WebhookTools(Webhooks(relay: 'wss://example.com', dir: '${tmp.path}/webhooks', onWebhook: (_) {})),
      TelegramTools(Telegram(token: () => null, chatId: () => null, dir: '${tmp.path}/telegram', onMessage: (_) {})),
      CameraTools(onPhone: () => false, phone: (_) async => null),
      VoiceTools(
        speakers: VoiceSpeakers('${tmp.path}/voice_speakers.json', model: 'm'),
        levels: VoiceLevels(get: store.get, set: store.set),
        owner: VoiceProfile('${tmp.path}/voice_profile.json', model: 'm'),
        knownTools: () => const {},
      ),
    ]);
    worker = Workers.toolsFor(hostTools, const [], computer: false);
    // A computer-use worker's: commands, files, vault_list and vault_save of the host tools, the Mac's and the
    // phone's screens, report_progress.
    computer = Workers.toolsFor(hostTools, [ComputerTools(vault: vault), PhoneTools(phone: () => null)], computer: true);
  });

  tearDownAll(() => tmp.deleteSync(recursive: true));

  // Antigravity (agy) shares one budget of 20,000 tokens among the skills, workflows, subagents
  // and MCP tools of a session; over it, it drops the largest tools first and the model never gets
  // them (no error, no setting: it is a server-side flag, and alwaysLoad does not exempt a tool).
  // With agy 1.5.20 and the plugins installed here, Minerva's tools fit up to about 31,000 bytes
  // in all: at 38,000 it dropped mcp_add, show, start_worker and html. agy now gets only the core
  // tools upfront (the rest through load_tools), but Codex still gets every tool, and agy would
  // too if the loader went: the caps keep a margin for more skills or plugins; a new tool that
  // breaks them needs others made shorter.
  const totalCap = 28000;
  const toolCap = 1700;

  // What every request carries for Claude and Antigravity (design §3.1.4): the core tools, agy's
  // loader and the "More tools" catalog in the prompt. Kept well under the total, or deferring
  // stops paying: a tool most turns do not need belongs in the catalog, not in the core.
  const upfrontCap = 14000;

  test('all the brain\'s tools fit in Antigravity\'s budget, with a margin', () {
    final sizes = {for (final t in brain) t.name: _size(t)};
    final total = sizes.values.fold(0, (a, b) => a + b);
    final largest = (sizes.entries.toList()..sort((a, b) => b.value - a.value)).take(12);
    printOnFailure('total $total bytes in ${sizes.length} tools; largest: '
        '${largest.map((e) => '${e.key} ${e.value}').join(', ')}');
    expect(total, lessThanOrEqualTo(totalCap));
    expect({for (final e in sizes.entries) if (e.value > toolCap) e.key: e.value}, isEmpty);
  });

  test('so do a worker\'s', () {
    final total = worker.fold(0, (a, t) => a + _size(t));
    expect(total, lessThanOrEqualTo(totalCap));
    expect([for (final t in worker) if (_size(t) > toolCap) t.name], isEmpty);
    final names = worker.map((t) => t.name).toSet();
    expect(names, containsAll(['computer_use', 'report_progress']));
    expect(names, isNot(anyElement(isIn(['click', 'screen']))));
  });

  test('and a computer-use worker\'s, with the screens\' tools', () {
    final total = computer.fold(0, (a, t) => a + _size(t));
    printOnFailure('computer-use worker: ${computer.length} tools, $total bytes');
    expect(total, lessThanOrEqualTo(totalCap));
    expect([for (final t in computer) if (_size(t) > toolCap) t.name], isEmpty);
    expect(computer.map((t) => t.name), containsAll(['screen', 'click', 'type_text', 'phone_click', 'run_command']));
  });

  test('a computer-use worker gets the screens\' tools and only commands, files, vault_list and vault_save besides', () {
    expect(computer.map((t) => t.name).toSet(), {
      // The Mac.
      'ui_tree', 'screen', 'zoom', 'apps', 'windows', 'click', 'type_text', 'press_key', 'scroll', 'open', 'activate',
      'batch',
      // The phone.
      'phone_screen', 'phone_ui_tree', 'phone_click', 'phone_type', 'phone_key', 'phone_scroll', 'phone_swipe',
      'phone_open', 'phone_apps', 'phone_batch',
      // Host tools.
      'run_command', 'read_file', 'write_file', 'list_dir', 'vault_list', 'vault_save',
      'report_progress',
    });
    // A focused list: well under the plain worker's.
    final total = computer.fold(0, (a, t) => a + _size(t));
    expect(total, lessThan(worker.fold(0, (a, t) => a + _size(t)) + 6000));
    expect(total, lessThanOrEqualTo(10000));
  });

  test('the brain has no screen tools: it hands screens to computer_use', () {
    final names = {for (final t in brain) t.name};
    expect(names, contains('computer_use'));
    expect(ToolCatalog.core, contains('computer_use'));
    for (final t in [...ComputerTools(vault: null).tools, ...PhoneTools(phone: () => null).tools]) {
      expect(names, isNot(contains(t.name)), reason: t.name);
    }
  });

  test('what loads upfront stays small', () {
    final deferred = ToolCatalog.deferredOf(brain);
    final catalog = utf8.encode(ToolCatalog.promptSection(brain, DisplayMcpServer.loaderHint)).length;
    final server = DisplayMcpServer(tools: brain, handler: (_, _) => const ToolResult(''), deferred: deferred, loader: true);
    final tools = server.listed.fold(0, (a, t) => a + _size(t));
    printOnFailure('upfront: ${server.listed.length} tools, $tools bytes, catalog $catalog bytes');
    // ignore: avoid_print
    print('brain: ${brain.length} tools, ${brain.fold(0, (a, t) => a + _size(t))} bytes; upfront ${server.listed.length} '
        'tools $tools bytes + catalog $catalog = ${tools + catalog}; worker ${worker.fold(0, (a, t) => a + _size(t))}; '
        'computer-use worker ${computer.length} tools ${computer.fold(0, (a, t) => a + _size(t))}');
    expect(server.listed.map((t) => t.name), containsAll(['load_tools', 'use_tool', 'show', 'run_command']));
    expect(server.listed.map((t) => t.name), isNot(contains('routine')));
    expect(server.listed.map((t) => t.name), isNot(contains('phone_call')));
    expect(server.listed.map((t) => t.name), isNot(contains('contact')));
    expect(tools + catalog, lessThanOrEqualTo(upfrontCap));
  });

  test('every deferred tool has a line in the catalog, and every core tool exists', () {
    final names = {for (final t in brain) t.name};
    expect(ToolCatalog.core.difference(names), isEmpty, reason: 'core tools that do not exist');
    expect(ToolCatalog.deferredOf(brain).difference(ToolCatalog.deferredNames), isEmpty, reason: 'tools with no line');
    expect(ToolCatalog.deferredNames.difference(names), isEmpty, reason: 'lines for tools that do not exist');
    expect(ToolCatalog.deferredNames.intersection(ToolCatalog.core), isEmpty);
    final section = ToolCatalog.promptSection(brain, 'load them');
    expect(section, contains('- routine: reminders and routines'));
    expect(section, contains('- contact:'));
    expect(section, isNot(contains('- show')));
    expect(ToolCatalog.promptSection(brain.where((t) => ToolCatalog.core.contains(t.name)), 'x'), isEmpty);
  });

  test('the brain has every tool once', () {
    final names = [for (final t in brain) t.name];
    expect(names.toSet(), hasLength(names.length));
    expect(names, containsAll(['show', 'html', 'start_worker', 'phone_call', 'contact', 'mcp_add', 'message_worker', 'routine', 'todo', 'webhook', 'voice']));
  });

  test('tool budgets hold across macOS, Linux and Windows OS-aware descriptions', () async {
    for (final os in const [HostOs.macos, HostOs.linux, HostOs.windows]) {
      final osStore = Store.memory(tmp.path);
      final osVault = await Vault.open('${tmp.path}/vault-${os.name}', keys: MemorySecrets());
      final osMcp = ExternalMcp('${tmp.path}/mcp-${os.name}.json', fill: osVault.substitute);
      final osProjects = Projects('${tmp.path}/projects');
      final osHost = [
        CommandTools(vault: osVault, os: os),
        MemoryTools(osStore, readOnly: true),
        HistoryTools(osStore),
        SkillTools('${tmp.path}/skills', readOnly: true),
        VaultTools(osVault, worker: true),
        McpTools(osMcp, readOnly: true),
        ProjectViews(store: osStore, projects: osProjects),
      ];
      final osWorkers = Workers(
        store: osStore,
        hostTools: osHost,
        projects: osProjects,
        notify: (_) {},
        phoneCallAvailable: () => true,
        os: os,
      );
      final osBrain = Assistant.brainTools([
        CommandTools(vault: osVault, os: os),
        VaultTools(osVault),
        McpTools(osMcp),
        MemoryTools(osStore),
        HistoryTools(osStore),
        ContactTools(store: osStore, onPhone: () => false, phone: (_) async => null),
        SkillTools('${tmp.path}/skills'),
        osWorkers,
        Routines(store: osStore, notify: (_) {}, projects: osProjects, os: os),
        Todos(store: osStore, projects: osProjects),
        ProjectViews(store: osStore, projects: osProjects),
        WebhookTools(Webhooks(relay: 'wss://example.com', dir: '${tmp.path}/webhooks', onWebhook: (_) {})),
        TelegramTools(Telegram(token: () => null, chatId: () => null, dir: '${tmp.path}/telegram', onMessage: (_) {})),
        CameraTools(onPhone: () => false, phone: (_) async => null),
        VoiceTools(
          speakers: VoiceSpeakers('${tmp.path}/voice_speakers.json', model: 'm'),
          levels: VoiceLevels(get: osStore.get, set: osStore.set),
          owner: VoiceProfile('${tmp.path}/voice_profile.json', model: 'm'),
          knownTools: () => const {},
        ),
      ]);
      final osWorker = Workers.toolsFor(osHost, const [], computer: false, os: os);
      final osComputer = Workers.toolsFor(
        osHost,
        [ComputerTools(vault: osVault), PhoneTools(phone: () => null)],
        computer: true,
        os: os,
      );
      final brainTotal = osBrain.fold(0, (a, t) => a + _size(t));
      final workerTotal = osWorker.fold(0, (a, t) => a + _size(t));
      final computerTotal = osComputer.fold(0, (a, t) => a + _size(t));
      final deferred = ToolCatalog.deferredOf(osBrain);
      final catalog = utf8.encode(ToolCatalog.promptSection(osBrain, DisplayMcpServer.loaderHint)).length;
      final server = DisplayMcpServer(tools: osBrain, handler: (_, _) => const ToolResult(''), deferred: deferred, loader: true);
      final upfront = server.listed.fold(0, (a, t) => a + _size(t)) + catalog;
      expect(brainTotal, lessThanOrEqualTo(totalCap), reason: '${os.name} brain=$brainTotal');
      expect([for (final t in osBrain) if (_size(t) > toolCap) t.name], isEmpty, reason: os.name);
      expect(upfront, lessThanOrEqualTo(upfrontCap), reason: '${os.name} upfront=$upfront');
      expect(workerTotal, lessThanOrEqualTo(totalCap), reason: '${os.name} worker=$workerTotal');
      expect(computerTotal, lessThanOrEqualTo(10000), reason: '${os.name} computer=$computerTotal');
      osStore.close();
    }
  });
}
