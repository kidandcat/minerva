import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../store/store.dart';
import '../workers/workers.dart';

/// The desktop's projects and workers board as it travels to the phone (the `projects` message,
/// see protocol.dart), and as the phone keeps it for its projects page.
///
/// Times are ms since epoch. Safety caps keep WebSocket payloads bounded while still sending
/// full project statuses, worker progress notes, and multi-line worker reports so expanded cards
/// on the phone show the complete content without cutting off after a few lines.
class SentProjects extends ChangeNotifier {
  /// The desktop has sent its board (a desktop from before there was one never does).
  bool known = false;

  /// Its projects, running ones first then the most recently active.
  List<ProjectInfo> projects = const [];

  /// Running and recently finished workers outside any project, running first then newest.
  List<WorkerInfo> adHoc = const [];

  /// Open generic to-dos (`project == ''`), in insertion order.
  List<TodoItem> genericTodos = const [];

  /// Pending proactive task suggestions (up to 4) synced from the desktop.
  List<ProactiveProposal> proposals = const [];

  /// The `projects` message for [projects], [adHoc], generic [todos], and pending [proposals],
  /// from the desktop.
  static Map<String, Object?> message(
    List<ProjectInfo> projects,
    List<WorkerInfo> adHoc, {
    List<TodoItem> todos = const [],
    List<ProactiveProposal> proposals = const [],
  }) => {
        'projects': [for (final p in projects) projectToJson(p)],
        'workers': [for (final w in adHoc) workerToJson(w)],
        if (todos.isNotEmpty) 'todos': [for (final t in todos) todoToJson(t)],
        if (proposals.isNotEmpty) 'proposals': [for (final p in proposals) proposalToJson(p)],
      };

  /// The board in a `projects` message.
  void apply(Map<String, dynamic> m) {
    known = true;
    projects = [
      for (final p in m['projects'] is List ? m['projects'] as List : const [])
        ?projectFromJson(p),
    ];
    adHoc = [
      for (final w in m['workers'] is List ? m['workers'] as List : const [])
        ?workerFromJson(w),
    ];
    genericTodos = [
      for (final t in m['todos'] is List ? m['todos'] as List : const [])
        ?todoFromJson(t, project: ''),
    ];
    proposals = [
      for (final p in m['proposals'] is List ? m['proposals'] as List : const [])
        ?proposalFromJson(p),
    ];
    notifyListeners();
  }

  /// Optimistically removes proactive proposal [id] when the user launches or dismisses it on
  /// the phone, before the desktop pushes back the authoritative board.
  void removeProposalLocal(int id) {
    final next = [
      for (final p in proposals)
        if (p.id != id) p,
    ];
    if (next.length == proposals.length) return;
    proposals = next;
    notifyListeners();
  }

  /// Optimistically updates local open to-dos when the user toggles a checkbox on the phone,
  /// before the desktop pushes back the authoritative board.
  void setTodoDoneLocal(int id, {bool done = true}) {
    if (!done) return;
    var changed = false;
    final nextGeneric = [
      for (final t in genericTodos)
        if (t.id != id) t,
    ];
    if (nextGeneric.length != genericTodos.length) {
      genericTodos = nextGeneric;
      changed = true;
    }
    final nextProjects = <ProjectInfo>[];
    for (final p in projects) {
      if (p.todos.any((t) => t.id == id)) {
        changed = true;
        nextProjects.add(ProjectInfo(
          name: p.name,
          summary: p.summary,
          status: p.status,
          statusUpdated: p.statusUpdated,
          stats: p.stats,
          icon: p.icon,
          todos: [for (final t in p.todos) if (t.id != id) t],
          pendingViews: p.pendingViews,
          modified: p.modified,
          worker: p.worker,
          runningWorkers: p.runningWorkers,
        ));
      } else {
        nextProjects.add(p);
      }
    }
    if (changed) {
      projects = nextProjects;
      notifyListeners();
    }
  }

  /// Looks up pending project view [id] in the latest synced board.
  ProjectViewItem? findProjectView(int id) {
    for (final p in projects) {
      for (final v in p.pendingViews) {
        if (v.id == id) return v;
      }
    }
    return null;
  }

  /// Optimistically removes pending project view [id] when the user dismisses it on the phone,
  /// before the desktop pushes back the authoritative board.
  void dismissProjectViewLocal(int id) {
    var changed = false;
    final nextProjects = <ProjectInfo>[];
    for (final p in projects) {
      if (p.pendingViews.any((v) => v.id == id)) {
        changed = true;
        nextProjects.add(ProjectInfo(
          name: p.name,
          summary: p.summary,
          status: p.status,
          statusUpdated: p.statusUpdated,
          stats: p.stats,
          icon: p.icon,
          todos: p.todos,
          pendingViews: [for (final v in p.pendingViews) if (v.id != id) v],
          modified: p.modified,
          worker: p.worker,
          runningWorkers: p.runningWorkers,
        ));
      } else {
        nextProjects.add(p);
      }
    }
    if (changed) {
      projects = nextProjects;
      notifyListeners();
    }
  }

  /// Forgets the board (the desktop left).
  void clear() {
    if (!known && projects.isEmpty && adHoc.isEmpty && genericTodos.isEmpty && proposals.isEmpty) return;
    known = false;
    projects = const [];
    adHoc = const [];
    genericTodos = const [];
    proposals = const [];
    notifyListeners();
  }

  /// Projects with a worker running now, then the running ad-hoc workers: the top of the page.
  List<ProjectInfo> get runningProjects => [for (final p in projects) if (p.running) p];
  List<WorkerInfo> get runningAdHoc => [for (final w in adHoc) if (w.running) w];

  /// Ad-hoc workers that finished recently.
  List<WorkerInfo> get finishedAdHoc => [for (final w in adHoc) if (!w.running) w];

  /// The other projects, ordered by latest worker time, falling back to status update then name.
  List<ProjectInfo> get idleProjects => [for (final p in projects) if (!p.running) p]
    ..sort(ProjectInfo.compareIdle);

  /// How many workers run now.
  int get runningCount =>
      runningAdHoc.length +
      projects.fold(0, (n, p) => n + (p.runningWorkers.isNotEmpty ? p.runningWorkers.length : (p.running ? 1 : 0)));

  static const maxTitleChars = 500;
  static const maxProgressChars = 4000;
  static const maxResultChars = 4000;
  static const maxStatusChars = 4000;
  static const maxStatsChars = 1000;
  static const maxSummaryChars = 1000;
  static const maxTodoChars = 1000;
  static const maxProposalWhyChars = 1000;
  static const maxProposalPromptChars = 4000;
  static const maxProjectViewsPerProject = 10;
  static const maxProjectViewJsonChars = 24000;

  static String? _cut(String? s, int most) {
    if (s == null) return null;
    final t = s.trim();
    return t.length <= most ? t : '${t.substring(0, most)}…';
  }

  static Map<String, Object?> workerToJson(WorkerInfo w) => {
        'id': w.id,
        'title': _cut(w.title, maxTitleChars),
        'status': w.status,
        'started': w.started.millisecondsSinceEpoch,
        if (w.finished != null) 'finished': w.finished!.millisecondsSinceEpoch,
        if (w.model != null) 'model': w.model,
        if (w.project != null) 'project': w.project,
        if (w.progress != null && w.progress!.trim().isNotEmpty) 'progress': _cut(w.progress, maxProgressChars),
        if (w.result != null && w.result!.trim().isNotEmpty) 'result': _cut(w.result, maxResultChars),
        if (w.question != null && w.question!.trim().isNotEmpty) 'question': _cut(w.question, maxProgressChars),
        if (w.computer) 'computer': true,
        if (w.phoneCall) 'phone_call': true,
      };

  static WorkerInfo? workerFromJson(Object? j) {
    if (j case {'id': final num id, 'title': final String title, 'status': final String status, 'started': final num started}) {
      final finished = j['finished'];
      return WorkerInfo(
        id: id.toInt(),
        title: title,
        status: status,
        started: DateTime.fromMillisecondsSinceEpoch(started.toInt()),
        finished: finished is num ? DateTime.fromMillisecondsSinceEpoch(finished.toInt()) : null,
        model: j['model'] as String?,
        project: j['project'] as String?,
        progress: j['progress'] as String?,
        result: j['result'] as String?,
        computer: j['computer'] == true,
        phoneCall: j['phone_call'] == true,
        question: j['question'] as String?,
      );
    }
    return null;
  }

  static Map<String, Object?> projectToJson(ProjectInfo p) => {
        'name': p.name,
        'summary': _cut(p.summary, maxSummaryChars),
        'status': _cut(p.status, maxStatusChars),
        if (p.statusUpdated != null) 'status_at': p.statusUpdated!.millisecondsSinceEpoch,
        if (p.stats != null && p.stats!.trim().isNotEmpty) 'stats': _cut(p.stats, maxStatsChars),
        if (p.icon != null && p.icon!.isNotEmpty) 'icon': p.icon,
        if (p.todos.isNotEmpty) 'todos': [for (final t in p.todos) todoToJson(t)],
        if (p.pendingViews.isNotEmpty)
          'views': [
            for (final v in p.pendingViews.take(maxProjectViewsPerProject)) ?projectViewToJson(v),
          ],
        'modified': p.modified.millisecondsSinceEpoch,
        // Its latest worker when none runs (the running ones are in `running`).
        if (p.worker != null && p.runningWorkers.isEmpty) 'worker': workerToJson(p.worker!),
        if (p.runningWorkers.isNotEmpty) 'running': [for (final w in p.runningWorkers) workerToJson(w)],
      };

  static ProjectInfo? projectFromJson(Object? j) {
    if (j case {'name': final String name, 'modified': final num modified}) {
      final statusAt = j['status_at'];
      final rawStats = j['stats'] is String ? (j['stats'] as String).trim() : null;
      final rawIcon = j['icon'] is String ? (j['icon'] as String).trim() : null;
      final running = [
        for (final w in j['running'] is List ? j['running'] as List : const [])
          ?workerFromJson(w),
      ];
      final todos = [
        for (final t in j['todos'] is List ? j['todos'] as List : const [])
          ?todoFromJson(t, project: name),
      ];
      final views = [
        for (final v in j['views'] is List ? j['views'] as List : const [])
          ?projectViewFromJson(v, project: name),
      ];
      return ProjectInfo(
        name: name,
        summary: j['summary'] is String ? j['summary'] as String : '',
        status: j['status'] as String?,
        statusUpdated: statusAt is num ? DateTime.fromMillisecondsSinceEpoch(statusAt.toInt()) : null,
        stats: rawStats != null && rawStats.isNotEmpty ? rawStats : null,
        icon: rawIcon != null && rawIcon.isNotEmpty ? rawIcon : null,
        todos: todos,
        pendingViews: views,
        modified: DateTime.fromMillisecondsSinceEpoch(modified.toInt()),
        worker: running.isNotEmpty ? running.first : workerFromJson(j['worker']),
        runningWorkers: running,
      );
    }
    return null;
  }

  static Map<String, Object?> todoToJson(TodoItem t) => {
        'id': t.id,
        'text': _cut(t.text, maxTodoChars),
        'created_at': t.createdAt.millisecondsSinceEpoch,
      };

  static TodoItem? todoFromJson(Object? j, {required String project}) {
    if (j case {'id': final num id, 'text': final String text}) {
      final created = j['created_at'];
      return TodoItem(
        id: id.toInt(),
        project: project,
        text: text,
        done: false,
        createdAt: created is num ? DateTime.fromMillisecondsSinceEpoch(created.toInt()) : DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
    return null;
  }

  static Map<String, Object?> proposalToJson(ProactiveProposal p) => {
        'id': p.id,
        'title': _cut(p.title, maxTitleChars),
        'project': p.project,
        'why': _cut(p.why, maxProposalWhyChars),
        if (p.prompt.trim().isNotEmpty) 'prompt': _cut(p.prompt, maxProposalPromptChars),
        'created_at': p.createdAt.millisecondsSinceEpoch,
      };

  static ProactiveProposal? proposalFromJson(Object? j) {
    if (j case {'id': final num id, 'title': final String title, 'why': final String why}) {
      final created = j['created_at'];
      return ProactiveProposal(
        id: id.toInt(),
        title: title,
        project: j['project'] is String ? j['project'] as String : '',
        why: why,
        prompt: j['prompt'] is String ? j['prompt'] as String : '',
        status: 'pending',
        createdAt: created is num ? DateTime.fromMillisecondsSinceEpoch(created.toInt()) : DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
    return null;
  }

  static Map<String, Object?>? projectViewToJson(ProjectViewItem v) {
    final encoded = jsonEncode(v.view);
    if (encoded.length > maxProjectViewJsonChars) {
      // Fallback to a compact text summary if a view somehow exceeds the wire budget.
      return {
        'id': v.id,
        'title': _cut(v.title, maxTitleChars),
        if (v.summary.trim().isNotEmpty) 'summary': _cut(v.summary, maxSummaryChars),
        'view': {
          'title': _cut(v.title, maxTitleChars),
          'body': [
            {'type': 'text', 'text': _cut(v.label, maxResultChars)},
          ],
        },
        'created_at': v.createdAt.millisecondsSinceEpoch,
      };
    }
    return {
      'id': v.id,
      'title': _cut(v.title, maxTitleChars),
      if (v.summary.trim().isNotEmpty) 'summary': _cut(v.summary, maxSummaryChars),
      'view': v.view,
      'created_at': v.createdAt.millisecondsSinceEpoch,
    };
  }

  static ProjectViewItem? projectViewFromJson(Object? j, {required String project}) {
    if (j case {'id': final num id, 'title': final String title, 'view': final Map view}) {
      final created = j['created_at'];
      return ProjectViewItem(
        id: id.toInt(),
        project: project,
        title: title,
        summary: j['summary'] is String ? j['summary'] as String : '',
        view: Map<String, dynamic>.from(view),
        status: 'pending',
        createdAt: created is num
            ? DateTime.fromMillisecondsSinceEpoch(created.toInt())
            : DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
    return null;
  }
}
