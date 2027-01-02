import 'package:flutter/foundation.dart';

import '../mcp/display_mcp_server.dart';
import '../projects/projects.dart';
import '../store/store.dart';
import '../tools/tool_provider.dart';

/// Reactive store-backed to-do list shared between the UI (macOS & mobile) and the brain's `todo`
/// tool. Items can be generic (`project == ''`) or attached to a project.
class Todos extends ToolProvider with ChangeNotifier {
  Todos({required this.store, this.projects});

  final Store store;

  /// Optional projects directory used to normalize and validate project names from tool calls.
  final Projects? projects;

  static const todoTool = McpTool(
    'todo',
    'Manage the user\'s on-screen to-do list (generic or per project, shown as badges and inside project cards). '
        'Actions: add (text, project?), done (id, done?: true), delete (id), list (project?, include_done?). '
        'Omit project (or "") for generic todos.',
    {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['add', 'done', 'delete', 'list'],
        },
        'text': {'type': 'string', 'description': 'To-do text (for add).'},
        'project': {'type': 'string', 'description': 'Project name, or "" for generic.'},
        'id': {'type': 'integer', 'description': 'To-do id (for done, delete).'},
        'done': {'type': 'boolean', 'description': 'true to mark done (default), false to reopen.'},
        'include_done': {'type': 'boolean', 'description': 'Include completed to-dos (for list).'},
      },
      'required': ['action'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    ),
  );

  @override
  List<McpTool> get tools => const [todoTool];

  // ------------------------------------------------------------------ reactive API (shared with UI)

  List<TodoItem> list({String? project, bool includeDone = false}) =>
      store.listTodos(project: project, includeDone: includeDone);

  /// Open generic to-dos (`project == ''`), in insertion order.
  List<TodoItem> openGeneric() => store.listTodos(project: '', includeDone: false);

  /// Open to-dos for [project] (case-insensitive), in insertion order.
  List<TodoItem> openForProject(String project) => store.listTodos(project: project, includeDone: false);

  /// Open to-do counts keyed by lowercase project name (`''` for generic to-dos).
  Map<String, int> openCountsByProject() => store.openTodoCountsByProject();

  /// Open to-dos grouped by lowercase project name (`''` for generic to-dos).
  Map<String, List<TodoItem>> openByProject() => store.openTodosByProject();

  /// Adds a new open to-do and notifies listeners.
  int add(String text, {String project = ''}) {
    final id = store.addTodo(text, project: project);
    notifyListeners();
    return id;
  }

  /// Marks to-do [id] done (or reopens it when [done] is false) and notifies listeners if found.
  bool setDone(int id, {bool done = true}) {
    final ok = store.setTodoDone(id, done: done);
    if (ok) notifyListeners();
    return ok;
  }

  /// Deletes to-do [id] and notifies listeners if found.
  bool delete(int id) {
    final ok = store.deleteTodo(id);
    if (ok) notifyListeners();
    return ok;
  }

  // ------------------------------------------------------------------ MCP tool

  ({String? canonical, String? error}) _resolveProject(String raw, {bool strict = false}) {
    final p = raw.trim();
    if (p.isEmpty) return (canonical: '', error: null);
    final ps = projects;
    if (ps == null) return (canonical: p, error: null);
    final known = ps.list();
    final match = known.where((e) => e.name.toLowerCase() == p.toLowerCase()).firstOrNull?.name;
    if (match != null) return (canonical: match, error: null);
    if (!strict) return (canonical: p, error: null);
    final names = known.map((e) => e.name).join(', ');
    return (
      canonical: null,
      error: 'error: no project "$p". Projects: ${names.isEmpty ? '(none)' : names} '
          '(or omit project for a generic todo)',
    );
  }

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name != todoTool.name) return ToolResult.error('error: unknown tool $name');
    final action = (args['action'] as String? ?? '').trim();
    switch (action) {
      case 'add':
        final text = (args['text'] as String? ?? '').trim();
        if (text.isEmpty) return const ToolResult.error('error: text is required');
        final rawProject = args['project'];
        if (rawProject != null && rawProject is! String) {
          return const ToolResult.error('error: project must be a string');
        }
        final resolved = _resolveProject((rawProject as String?) ?? '', strict: true);
        if (resolved.error != null) return ToolResult.error(resolved.error!);
        final project = resolved.canonical!;
        final id = add(text, project: project);
        return ToolResult(project.isEmpty ? 'added todo $id: $text' : 'added todo $id [$project]: $text');

      case 'done':
        final id = (args['id'] as num?)?.toInt();
        if (id == null) return const ToolResult.error('error: id is required');
        final doneVal = args['done'];
        if (doneVal != null && doneVal is! bool) {
          return const ToolResult.error('error: done must be a boolean');
        }
        final done = doneVal as bool? ?? true;
        if (!setDone(id, done: done)) return ToolResult.error('error: no todo $id');
        return ToolResult(done ? 'marked todo $id done' : 'reopened todo $id');

      case 'delete':
        final id = (args['id'] as num?)?.toInt();
        if (id == null) return const ToolResult.error('error: id is required');
        if (!delete(id)) return ToolResult.error('error: no todo $id');
        return ToolResult('deleted todo $id');

      case 'list':
        String? project;
        if (args.containsKey('project') && args['project'] != null) {
          if (args['project'] is! String) {
            return const ToolResult.error('error: project must be a string');
          }
          project = _resolveProject(args['project'] as String, strict: false).canonical;
        }
        final includeDone = args['include_done'] == true;
        final items = list(project: project, includeDone: includeDone);
        if (items.isEmpty) {
          if (project == null) return ToolResult(includeDone ? 'no todos' : 'no open todos');
          if (project.isEmpty) return ToolResult(includeDone ? 'no generic todos' : 'no open generic todos');
          return ToolResult(includeDone ? 'no todos for $project' : 'no open todos for $project');
        }
        final showProject = project == null;
        return ToolResult([
          for (final t in items)
            '[${t.id}] [${t.done ? 'x' : ' '}]${showProject && !t.isGeneric ? ' (${t.project})' : ''} ${t.text}',
        ].join('\n'));

      default:
        return ToolResult.error('error: unknown action "$action" (expected add, done, delete, list)');
    }
  }
}
