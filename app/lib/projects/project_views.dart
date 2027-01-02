import 'package:flutter/foundation.dart';

import '../mcp/display_mcp_server.dart';
import '../store/store.dart';
import '../tools/tool_provider.dart';
import 'projects.dart';

/// Reactive store-backed pending interactive `show` views/reports attached to project cards,
/// shared between Minerva's UI (macOS & mobile), the main brain, and background workers.
class ProjectViews extends ToolProvider with ChangeNotifier {
  ProjectViews({required this.store, this.projects});

  final Store store;

  /// Optional projects directory used to normalize and validate project names from tool calls.
  final Projects? projects;

  static const projectViewTool = McpTool(
    'project_view',
    'Leave pending scrollable interactive `show` views/reports on a project card. '
        'Actions: add(project,title,subtitle?,summary?,body?|content?), list(project?,include_dismissed?), dismiss(id), delete(id). '
        'body: `show` nodes (stats,table,cards,steps,callout,text,kv,chart,chips,buttons,row,column,grid). '
        'ALWAYS end `add` views with a `buttons` node of concrete next-step actions '
        '(items: str or {label,worker?:{title?,task,project?},message?,dismiss?}).',
    {
      'type': 'object',
      'properties': {
        'action': {'type': 'string', 'enum': ['add', 'list', 'dismiss', 'delete']},
        'project': {'type': 'string'},
        'title': {'type': 'string'},
        'subtitle': {'type': 'string'},
        'summary': {'type': 'string'},
        'body': {'type': 'array', 'items': {'type': 'object'}},
        'content': {'type': 'string'},
        'id': {'type': 'integer'},
        'include_dismissed': {'type': 'boolean'},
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
  List<McpTool> get tools => const [projectViewTool];

  // ------------------------------------------------------------------ reactive API (shared with UI)

  ProjectViewItem? byId(int id) => store.projectViewById(id);

  List<ProjectViewItem> list({String? project, bool includeDismissed = false}) =>
      store.listProjectViews(project: project, includeDismissed: includeDismissed);

  List<ProjectViewItem> pendingForProject(String project) =>
      store.listProjectViews(project: project, includeDismissed: false);

  Map<String, List<ProjectViewItem>> pendingByProject() => store.pendingProjectViewsByProject();

  /// Adds a pending `show` view to [project] and notifies listeners.
  int add({
    required String project,
    required String title,
    String summary = '',
    required Map<String, dynamic> view,
  }) {
    final id = store.addProjectView(
      project: project,
      title: title,
      summary: summary,
      view: view,
    );
    notifyListeners();
    return id;
  }

  /// Marks pending project view [id] as dismissed and notifies listeners if changed.
  bool dismiss(int id) {
    final ok = store.dismissProjectView(id);
    if (ok) notifyListeners();
    return ok;
  }

  /// Permanently deletes project view [id] and notifies listeners if changed.
  bool delete(int id) {
    final ok = store.deleteProjectView(id);
    if (ok) notifyListeners();
    return ok;
  }

  /// Saves a pending project view from `show` tool arguments when `args['project']` is set.
  /// Returns `(id, project, error)`.
  ({int? id, String? project, String? error}) addFromShowArgs(Map<String, dynamic> args) {
    final rawProject = args['project'];
    if (rawProject is! String || rawProject.trim().isEmpty) {
      return (id: null, project: null, error: 'error: project is required');
    }
    final resolved = _resolveProject(rawProject, strict: true);
    if (resolved.error != null) {
      return (id: null, project: null, error: resolved.error);
    }
    final built = buildShowPayload(args);
    if (built.error != null) {
      return (id: null, project: null, error: built.error);
    }
    final project = resolved.canonical!;
    final title = built.title!;
    final summary = (args['summary'] is String ? (args['summary'] as String).trim() : '');
    final id = add(
      project: project,
      title: title,
      summary: summary,
      view: built.view!,
    );
    return (id: id, project: project, error: null);
  }

  /// Builds and validates a `show` view payload (`title`, optional `subtitle`, `body`).
  /// Supports `body` (array of node maps) and/or `content` (Markdown string fallback).
  static ({String? title, Map<String, dynamic>? view, String? error}) buildShowPayload(
    Map<String, dynamic> args,
  ) {
    final title = (args['title'] as String? ?? '').trim();
    if (title.isEmpty) {
      return (title: null, view: null, error: 'error: title is required');
    }
    final subtitle = args['subtitle'] is String ? (args['subtitle'] as String).trim() : '';
    final rawBody = args['body'];
    final rawContent = args['content'] is String ? (args['content'] as String).trim() : '';

    List<dynamic> body;
    if (rawBody is List && rawBody.isNotEmpty) {
      body = [
        for (final node in rawBody)
          if (node is Map) Map<String, dynamic>.from(node),
      ];
      if (body.isEmpty) {
        return (title: null, view: null, error: 'error: body must contain at least one display node object');
      }
    } else if (rawContent.isNotEmpty) {
      body = [
        {'type': 'text', 'text': rawContent},
      ];
    } else {
      return (title: null, view: null, error: 'error: body (or content) is required');
    }

    final view = <String, dynamic>{
      'title': title,
      if (subtitle.isNotEmpty) 'subtitle': subtitle,
      'body': body,
    };
    return (title: title, view: view, error: null);
  }

  // ------------------------------------------------------------------ MCP tool

  ({String? canonical, String? error}) _resolveProject(String raw, {bool strict = false}) {
    final p = raw.trim();
    if (p.isEmpty) {
      return (canonical: null, error: 'error: project is required');
    }
    final ps = projects;
    if (ps == null) return (canonical: p, error: null);
    final known = ps.list();
    final match = known.where((e) => e.name.toLowerCase() == p.toLowerCase()).firstOrNull?.name;
    if (match != null) return (canonical: match, error: null);
    if (!strict) return (canonical: p, error: null);
    final names = known.map((e) => e.name).join(', ');
    return (
      canonical: null,
      error: 'error: no project "$p". Projects: ${names.isEmpty ? '(none)' : names}',
    );
  }

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name != projectViewTool.name) return ToolResult.error('error: unknown tool $name');
    final action = (args['action'] as String? ?? '').trim();
    switch (action) {
      case 'add':
        final res = addFromShowArgs(args);
        if (res.error != null) return ToolResult.error(res.error!);
        final item = byId(res.id!);
        return ToolResult('added project view ${res.id} [${res.project}]: ${item?.label ?? args['title']}');

      case 'dismiss':
        final id = (args['id'] as num?)?.toInt();
        if (id == null) return const ToolResult.error('error: id is required');
        if (!dismiss(id)) return ToolResult.error('error: no pending project view $id');
        return ToolResult('dismissed project view $id');

      case 'delete':
        final id = (args['id'] as num?)?.toInt();
        if (id == null) return const ToolResult.error('error: id is required');
        if (!delete(id)) return ToolResult.error('error: no project view $id');
        return ToolResult('deleted project view $id');

      case 'list':
        String? project;
        if (args.containsKey('project') && args['project'] != null) {
          if (args['project'] is! String) {
            return const ToolResult.error('error: project must be a string');
          }
          final p = (args['project'] as String).trim();
          if (p.isNotEmpty) {
            project = _resolveProject(p, strict: false).canonical;
          }
        }
        final includeDismissed = args['include_dismissed'] == true;
        final items = list(project: project, includeDismissed: includeDismissed);
        if (items.isEmpty) {
          if (project == null) {
            return ToolResult(includeDismissed ? 'no project views' : 'no pending project views');
          }
          return ToolResult(
            includeDismissed ? 'no project views for $project' : 'no pending project views for $project',
          );
        }
        final showProject = project == null;
        return ToolResult([
          for (final v in items)
            '[${v.id}] [${v.isDismissed ? 'dismissed' : 'pending'}]${showProject ? ' (${v.project})' : ''} ${v.label}',
        ].join('\n'));

      default:
        return ToolResult.error('error: unknown action "$action" (expected add, list, dismiss, delete)');
    }
  }

  static final _buttonPressRe = RegExp(r'^\[display\] pressed button \d+ "(.+)" in ".*"$');

  /// Extracts the button label from a standard `DisplayController` button press event
  /// (`[display] pressed button N "<label>" in "<title>"`), or returns null.
  static String? extractPressedButtonLabel(String event) {
    final m = _buttonPressRe.firstMatch(event.trim());
    return m?.group(1);
  }

  /// Resolves any programmed [ProjectViewButtonAction] matching [event] on [item], or null when
  /// the event is a plain button/card/chip/row tap that should flow normally to the assistant.
  static ProjectViewButtonAction? matchButtonAction(ProjectViewItem item, String event) {
    final label = extractPressedButtonLabel(event);
    if (label == null) return null;
    return item.buttonActionFor(label);
  }
}
