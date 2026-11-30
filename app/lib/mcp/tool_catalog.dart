import 'display_mcp_server.dart';

/// Which of the brain's tools load upfront, and what the brain is told about the rest (design
/// §3.1.4). Every tool's schema is sent with every request it is loaded for, so only the ones
/// most turns need are; the brain loads the others when a task needs them (Claude Code's tool
/// search, or [DisplayMcpServer.loader] for Antigravity) from a one-line catalog in its prompt.
abstract final class ToolCatalog {
  /// Loaded upfront: the display, the Mac, files and commands, memory, history and workers.
  static const core = {
    'show',
    'update',
    'clear',
    'get_state',
    'snapshot',
    'html',
    'minerva_window',
    'screen',
    'zoom',
    'click',
    'type_text',
    'press_key',
    'scroll',
    'open',
    'run_command',
    'read_file',
    'write_file',
    'list_dir',
    'remember',
    'search_memories',
    'search_history',
    'read_skill',
    'start_worker',
    'message_worker',
    'telegram_send_file',
  };

  /// The deferred tools, one line each (or one line for a family), in the order the prompt lists
  /// them. A new tool that is not in [core] needs a line here (test/mcp/tool_budget_test.dart).
  static const deferred = <(List<String>, String)>[
    (['form'], 'show a form to get several values from the user; then wait for its submission'),
    (['video'], 'play a video file or stream on the display'),
    (['set_language'], 'switch Minerva\'s language for good'),
    (['apps', 'windows'], 'the running apps, and the on-screen windows (ids for screen)'),
    (['camera'], 'take a photo with the Mac\'s or the phone\'s camera and look at it'),
    (['vault_list'], 'the saved credentials: names and fields, never values'),
    (['vault_request'], 'ask the user for a missing credential with a form on the display'),
    (['vault_delete', 'vault_restore'], 'delete a credential, or restore one deleted in the last 30 days'),
    (['mcp_list', 'mcp_add', 'mcp_remove'], 'list, add and remove external MCP servers'),
    (['mcp_tools', 'mcp_call'], 'an external MCP server\'s tools (read their schemas first) and calling them'),
    (['forget_memory'], 'delete a saved memory'),
    (['save_skill', 'delete_skill'], 'create, replace or delete a saved skill'),
    (['list_workers', 'worker_status', 'stop_worker'], 'the running and recent workers, one\'s status and report, stop one'),
    (['routine'], 'reminders and routines: create, update, delete, log a run'),
    (['list_routines'], 'the routines and reminders, or one\'s run history'),
    (['webhook'], 'webhooks: create, update, rotate, pause, delete'),
    (['webhook_list'], 'the webhooks'),
    (
      [
        'phone_screen',
        'phone_ui_tree',
        'phone_apps',
        'phone_open',
        'phone_click',
        'phone_type',
        'phone_key',
        'phone_scroll',
        'phone_swipe',
      ],
      'see and use the user\'s phone while they are on the phone app',
    ),
    (['voice'], 'voice profiles and levels (owner only): list, name, level, merge, delete, level_tools'),
  ];

  /// Every name in [deferred].
  static final Set<String> deferredNames = {for (final (names, _) in deferred) ...names};

  /// The brain's tools of [tools] that are not loaded upfront.
  static Set<String> deferredOf(Iterable<McpTool> tools) => {for (final t in tools) if (!core.contains(t.name)) t.name};

  /// The catalog of the deferred tools among [tools], for the brain's prompt; [how] says how its
  /// brain loads one. Empty when there are none.
  static String promptSection(Iterable<McpTool> tools, String how) {
    final have = deferredOf(tools);
    final lines = [
      for (final (names, what) in deferred)
        if (names.where(have.contains).toList() case final present when present.isNotEmpty) '- ${present.join(', ')}: $what',
      // A tool with no line yet still gets its name.
      for (final name in have)
        if (!deferredNames.contains(name)) '- $name',
    ];
    if (lines.isEmpty) return '';
    return 'More tools:\n'
        '- These are not loaded yet: $how. Do it as part of the task, without mentioning it, and never '
        'tell the user a tool is missing without checking this list.\n'
        '${lines.join('\n')}';
  }
}
