import 'package:flutter/foundation.dart';

import '../workers/workers.dart';

/// The desktop's projects and workers board as it travels to the phone (the `projects` message,
/// see protocol.dart), and as the phone keeps it for its projects page.
///
/// Times are ms since epoch. Long texts are cut: the phone shows up to 3 lines of status (tap to
/// expand) and the first line of a report.
class SentProjects extends ChangeNotifier {
  /// The desktop has sent its board (a desktop from before there was one never does).
  bool known = false;

  /// Its projects, running ones first then the most recently active.
  List<ProjectInfo> projects = const [];

  /// Running and recently finished workers outside any project, running first then newest.
  List<WorkerInfo> adHoc = const [];

  /// The `projects` message for [projects] and [adHoc], from the desktop.
  static Map<String, Object?> message(List<ProjectInfo> projects, List<WorkerInfo> adHoc) => {
        'projects': [for (final p in projects) projectToJson(p)],
        'workers': [for (final w in adHoc) workerToJson(w)],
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
    notifyListeners();
  }

  /// Forgets the board (the desktop left).
  void clear() {
    if (!known && projects.isEmpty && adHoc.isEmpty) return;
    known = false;
    projects = const [];
    adHoc = const [];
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

  static String? _cut(String? s, int most) {
    if (s == null) return null;
    final t = s.trim();
    return t.length <= most ? t : '${t.substring(0, most)}…';
  }

  static Map<String, Object?> workerToJson(WorkerInfo w) => {
        'id': w.id,
        'title': _cut(w.title, 200),
        'status': w.status,
        'started': w.started.millisecondsSinceEpoch,
        if (w.finished != null) 'finished': w.finished!.millisecondsSinceEpoch,
        if (w.model != null) 'model': w.model,
        if (w.project != null) 'project': w.project,
        if (w.progress != null) 'progress': _cut(w.progress, 400),
        // Only its first line is shown (the outcome, see WorkerInfo.latest).
        if (w.result?.trim().split('\n').first case final first? when first.isNotEmpty) 'result': _cut(first, 300),
        if (w.computer) 'computer': true,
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
      );
    }
    return null;
  }

  static Map<String, Object?> projectToJson(ProjectInfo p) => {
        'name': p.name,
        'summary': _cut(p.summary, 200),
        'status': _cut(p.status, 500),
        if (p.statusUpdated != null) 'status_at': p.statusUpdated!.millisecondsSinceEpoch,
        if (p.stats != null && p.stats!.trim().isNotEmpty) 'stats': _cut(p.stats, 500),
        if (p.icon != null && p.icon!.isNotEmpty) 'icon': p.icon,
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
      return ProjectInfo(
        name: name,
        summary: j['summary'] is String ? j['summary'] as String : '',
        status: j['status'] as String?,
        statusUpdated: statusAt is num ? DateTime.fromMillisecondsSinceEpoch(statusAt.toInt()) : null,
        stats: rawStats != null && rawStats.isNotEmpty ? rawStats : null,
        icon: rawIcon != null && rawIcon.isNotEmpty ? rawIcon : null,
        modified: DateTime.fromMillisecondsSinceEpoch(modified.toInt()),
        worker: running.isNotEmpty ? running.first : workerFromJson(j['worker']),
        runningWorkers: running,
      );
    }
    return null;
  }
}
