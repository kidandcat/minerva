import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../workers/workers.dart';
import 'main_view.dart';
import 'workers_panel.dart';

typedef ProjectsBoardLayout = ({
  ProjectDensity density,
  List<ProjectInfo> left,
  List<ProjectInfo> right,
  int overflow,
});

/// The board floating around the idle orb:
/// - up to two side columns of projects ([Workers.projectsBoard]), using the left column first
///   and spilling cleanly across left and right when needed;
/// - each project shows a single-line persistent status, or integrated active worker info while a
///   worker runs in it;
/// - a temporary strip above the orb ([AdHocWorkersStrip]) for running or recently finished
///   ad-hoc workers that do not belong to a project.
class ProjectsPanel extends StatefulWidget {
  const ProjectsPanel({super.key, required this.workers});

  final Workers workers;

  /// Expands any project with multiple running workers into one card per running worker so each
  /// active worker shows its own elapsed time, model, title and progress.
  static List<ProjectInfo> expand(List<ProjectInfo> projects) => [
        for (final p in projects)
          if (p.runningWorkers.length > 1)
            for (final w in p.runningWorkers)
              ProjectInfo(
                name: p.name,
                summary: p.summary,
                status: p.status,
                statusUpdated: p.statusUpdated,
                modified: p.modified,
                worker: w,
                runningWorkers: [w],
              )
          else
            p,
      ];

  /// Distributes [projects] (expanding multi-worker projects into one card per running worker)
  /// across one column (at [ProjectDensity.full] when all fit) or two columns (stepping from
  /// [ProjectDensity.full] down to [ProjectDensity.line] until all fit, else capping at two
  /// columns of [ProjectDensity.line] plus [overflow]).
  static ProjectsBoardLayout layout(
    List<ProjectInfo> projects,
    double height,
    TextScaler scaler, {
    bool twoColumns = true,
  }) {
    final cards = expand(projects);
    if (cards.isEmpty || height <= 0) {
      return (density: ProjectDensity.full, left: const [], right: const [], overflow: 0);
    }

    double colHeight(List<ProjectInfo> items, ProjectDensity d) {
      var h = 0.0;
      for (var i = 0; i < items.length; i++) {
        if (i > 0) h += d.gap;
        h += ProjectCard.extent(items[i], ProjectCard.densityOf(items[i], d), scaler);
      }
      return h;
    }

    int fittingCount(List<ProjectInfo> items, ProjectDensity d, double room) {
      var used = 0.0;
      var n = 0;
      for (final p in items) {
        final next = used + (n == 0 ? 0 : d.gap) + ProjectCard.extent(p, ProjectCard.densityOf(p, d), scaler);
        if (next > room) break;
        used = next;
        n++;
      }
      return n;
    }

    if (colHeight(cards, ProjectDensity.full) <= height) {
      return (density: ProjectDensity.full, left: cards, right: const [], overflow: 0);
    }

    if (twoColumns) {
      for (final d in ProjectDensity.values) {
        int? bestK;
        var bestDiff = double.infinity;
        var bestLeftHeavier = false;
        for (var k = 1; k < cards.length; k++) {
          final leftH = colHeight(cards.sublist(0, k), d);
          if (leftH > height) break;
          final rightH = colHeight(cards.sublist(k), d);
          if (rightH > height) continue;
          final diff = (leftH - rightH).abs();
          final leftHeavier = leftH >= rightH;
          if (diff < bestDiff - 0.01 || ((diff - bestDiff).abs() <= 0.01 && leftHeavier && !bestLeftHeavier)) {
            bestDiff = diff;
            bestK = k;
            bestLeftHeavier = leftHeavier;
          }
        }
        if (bestK != null) {
          return (
            density: d,
            left: cards.sublist(0, bestK),
            right: cards.sublist(bestK),
            overflow: 0,
          );
        }
      }
    }

    const d = ProjectDensity.line;
    if (!twoColumns) {
      final fitAll = fittingCount(cards, d, height);
      if (fitAll >= cards.length) {
        return (density: d, left: cards, right: const [], overflow: 0);
      }
      final count = math.max(1, fittingCount(cards, d, height - d.gap - ProjectCard.moreExtent(scaler)));
      return (
        density: d,
        left: cards.sublist(0, count),
        right: const [],
        overflow: cards.length - count,
      );
    }

    final leftCount = math.max(1, fittingCount(cards, d, height));
    final rem = cards.sublist(leftCount);
    if (rem.isEmpty) {
      return (density: d, left: cards.sublist(0, leftCount), right: const [], overflow: 0);
    }
    final rightFitAll = fittingCount(rem, d, height);
    if (rightFitAll >= rem.length) {
      return (density: d, left: cards.sublist(0, leftCount), right: rem, overflow: 0);
    }
    final rightRoom = height - d.gap - ProjectCard.moreExtent(scaler);
    final rightCount = fittingCount(rem, d, rightRoom);
    return (
      density: d,
      left: cards.sublist(0, leftCount),
      right: rem.sublist(0, rightCount),
      overflow: cards.length - leftCount - rightCount,
    );
  }

  @override
  State<ProjectsPanel> createState() => _ProjectsPanelState();
}

/// How much a project card says, from the most to the least.
enum ProjectDensity {
  /// Idle: name, status icon/time, and 1-line status (~56 px).
  /// Active: name, spinner + elapsed, worker title, 2-line progress note, model (+extra) (~113 px).
  full(8, 8),

  /// Idle: tighter padding with 1-line status (~50 px).
  /// Active: name, spinner + elapsed, 1-line title + model, 1-line progress note (~68 px).
  snug(6, 6),

  /// Idle: single row with name · status + time (~30 px).
  /// Active cards never go below [snug], so active worker progress stays visible.
  line(5, 4);

  const ProjectDensity(this.padding, this.gap);

  /// A card's top and bottom padding.
  final double padding;

  /// The room between two cards.
  final double gap;
}

class _ProjectsPanelState extends State<ProjectsPanel> {
  static const _mostProjects = 60;
  static const _mostAdHoc = 12;

  /// How often (in ticks) project folders are rescanned; worker/status changes come via listener.
  static const _reload = 30;

  late List<ProjectInfo> _projects;
  late List<WorkerInfo> _adHoc;
  Timer? _tick;
  Timer? _fadeOut;
  bool _fadingAdHoc = false;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _load();
    widget.workers.addListener(_changed);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (++_ticks % _reload == 0) {
        _changed();
      } else if (_adHoc.isNotEmpty || _projects.any((p) => p.running)) {
        final nextAdHoc = _fetchAdHoc();
        _syncFade(nextAdHoc);
        setState(() => _adHoc = nextAdHoc);
      }
    });
  }

  @override
  void didUpdateWidget(ProjectsPanel old) {
    super.didUpdateWidget(old);
    if (old.workers != widget.workers) {
      old.workers.removeListener(_changed);
      widget.workers.addListener(_changed);
      _load();
    }
  }

  @override
  void dispose() {
    widget.workers.removeListener(_changed);
    _tick?.cancel();
    _fadeOut?.cancel();
    super.dispose();
  }

  List<WorkerInfo> _fetchAdHoc() => widget.workers.adHocBoard(limit: _mostAdHoc);

  void _load() {
    _projects = widget.workers.projectsBoard(limit: _mostProjects);
    _adHoc = _fetchAdHoc();
  }

  void _syncFade(List<WorkerInfo> nextAdHoc) {
    if (_adHoc.isNotEmpty && nextAdHoc.isEmpty) {
      _fadeOut?.cancel();
      _fadingAdHoc = true;
      _fadeOut = Timer(const Duration(milliseconds: 350), () {
        if (!mounted) return;
        setState(() => _fadingAdHoc = false);
      });
    } else if (nextAdHoc.isNotEmpty) {
      _fadeOut?.cancel();
      _fadingAdHoc = false;
    }
  }

  void _changed() {
    final nextAdHoc = _fetchAdHoc();
    _syncFade(nextAdHoc);
    setState(() {
      _projects = widget.workers.projectsBoard(limit: _mostProjects);
      _adHoc = nextAdHoc;
    });
  }

  Widget _column(
    BuildContext context,
    List<ProjectInfo> items,
    ProjectDensity density, {
    required EdgeInsets padding,
    required DateTime now,
    int overflow = 0,
  }) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: padding,
      child: ClipRect(
        child: SingleChildScrollView(
          // Never scrolled: only so a card taller than counted is cut off, not overflowing.
          physics: const NeverScrollableScrollPhysics(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (i, p) in items.indexed) ...[
                if (i > 0) SizedBox(height: density.gap),
                ProjectCard(
                  key: ProjectCard.keyFor(p),
                  project: p,
                  density: ProjectCard.densityOf(p, density),
                  now: now,
                ),
              ],
              if (overflow > 0) ...[
                if (items.isNotEmpty) SizedBox(height: density.gap),
                Center(
                  child: Text(
                    l.workersMore(overflow),
                    style: t.bodySmall?.copyWith(
                      color: Colors.white38,
                      fontSize: ProjectCard._smallSize,
                      height: ProjectCard._smallHeight,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_projects.isEmpty && _adHoc.isEmpty && !_fadingAdHoc) {
      return const SizedBox.shrink();
    }
    final now = DateTime.now();
    return LayoutBuilder(
      builder: (context, box) {
        final orb = OrbLayout.of(box.biggest);
        final scaler = MediaQuery.textScalerOf(context);
        final split = orb.showSides && _projects.isNotEmpty
            ? ProjectsPanel.layout(_projects, math.max(0.0, box.maxHeight - 26), scaler)
            : (density: ProjectDensity.full, left: const <ProjectInfo>[], right: const <ProjectInfo>[], overflow: 0);
        return Stack(
          fit: StackFit.expand,
          children: [
            if (orb.showSides && split.left.isNotEmpty)
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: orb.columnWidth,
                child: _column(
                  context,
                  split.left,
                  split.density,
                  padding: const EdgeInsets.fromLTRB(14, 14, 10, 12),
                  now: now,
                ),
              ),
            if (orb.showSides && (split.right.isNotEmpty || split.overflow > 0))
              Positioned(
                right: 0,
                top: 0,
                bottom: 0,
                width: orb.columnWidth,
                child: _column(
                  context,
                  split.right,
                  split.density,
                  padding: const EdgeInsets.fromLTRB(10, 14, 14, 12),
                  now: now,
                  overflow: split.overflow,
                ),
              ),
            if (orb.showTop && (_adHoc.isNotEmpty || _fadingAdHoc))
              Positioned(
                top: 0,
                left: orb.showSides ? orb.columnWidth : 0,
                right: orb.showSides ? orb.columnWidth : 0,
                height: orb.topRoom,
                child: AdHocWorkersStrip(workers: _adHoc, now: now),
              ),
          ],
        );
      },
    );
  }
}

/// A project's card in [ProjectsPanel], at a [ProjectDensity].
class ProjectCard extends StatelessWidget {
  const ProjectCard({super.key, required this.project, required this.density, required this.now});

  final ProjectInfo project;
  final ProjectDensity density;
  final DateTime now;

  // The text sizes and line heights, fixed so a card's height can be told before it is laid out.
  static const _nameSize = 14.0, _nameHeight = 1.25;
  static const _smallSize = 12.0, _smallHeight = 1.3, _noteHeight = 1.35;
  static const _icon = 14.0, _detailIcon = 12.0;

  /// The density [p]'s card shows at in a panel at [density]: a running worker's card never goes
  /// below [ProjectDensity.snug], so active worker progress stays readable.
  static ProjectDensity densityOf(ProjectInfo p, ProjectDensity density) =>
      density == ProjectDensity.line && p.running ? ProjectDensity.snug : density;

  /// Height of the "+N more" line at the bottom of a truncated column.
  static double moreExtent(TextScaler scaler) => (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();

  /// Unique widget key for a project or individual running-worker card.
  static ValueKey<String> keyFor(ProjectInfo p) {
    final active = _activeWorker(p);
    return ValueKey(active != null ? '${p.name}#${active.id}' : p.name);
  }

  static WorkerInfo? _activeWorker(ProjectInfo p) {
    if (p.runningWorkers.isNotEmpty) return p.runningWorkers.first;
    final w = p.worker;
    return w != null && w.running ? w : null;
  }

  static bool _hasActiveMeta(WorkerInfo active) => active.model?.isNotEmpty ?? false;

  /// The most [p]'s card can take up at [density].
  static double extent(ProjectInfo p, ProjectDensity density, TextScaler scaler) {
    final name = (scaler.scale(_nameSize) * _nameHeight).ceilToDouble();
    final small = (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();
    final notes = (scaler.scale(_smallSize) * _noteHeight * 2).ceilToDouble();
    final box = 2 + 2 * density.padding;
    final row1 = math.max(name, math.max(_icon, small));
    final active = _activeWorker(p);
    if (active != null) {
      final hasMeta = _hasActiveMeta(active);
      return box +
          switch (density) {
            ProjectDensity.full => row1 +
                4 +
                math.max(_detailIcon, small) +
                3 +
                notes +
                (hasMeta ? 5 + math.max(_detailIcon, small) : 0),
            ProjectDensity.snug || ProjectDensity.line => row1 + 2 + small + 2 + small,
          };
    }
    return box +
        switch (density) {
          ProjectDensity.full => row1 + (p.status.isNotEmpty ? 4 + small : 0),
          ProjectDensity.snug => row1 + (p.status.isNotEmpty ? 2 + small : 0),
          ProjectDensity.line => row1,
        };
  }

  @override
  Widget build(BuildContext context) {
    final p = project;
    final w = p.worker;
    final active = _activeWorker(p);
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final small = t.bodySmall?.copyWith(fontSize: _smallSize, height: _smallHeight);
    final note = small?.copyWith(height: _noteHeight);
    final nameStyle = t.labelLarge?.copyWith(color: Colors.white, fontSize: _nameSize, height: _nameHeight);

    final (statusColor, whenText, statusWidget) = () {
      if (active != null) {
        return (
          kPresenceWorkerAccent,
          workerDuration(active.elapsed(now)),
          WorkerStatusIcon(status: active.status, color: kPresenceWorkerAccent),
        );
      }
      if (w != null) {
        final (_, c) = workerStatusLook(l, w.status);
        final timeColor = w.status == 'failed' ? c : Colors.white38;
        return (timeColor, ago(l, w.finished ?? w.started, now), WorkerStatusIcon(status: w.status, color: c));
      }
      return (Colors.white38, ago(l, p.modified, now), null);
    }();

    final folder = Icon(
      Icons.folder_outlined,
      size: _icon,
      color: (active != null ? kPresenceWorkerAccent : kAccent).withValues(alpha: 0.85),
    );

    final Widget titleWidget = density == ProjectDensity.line && active == null
        ? Text.rich(
            TextSpan(children: [
              TextSpan(text: p.name),
              if (p.status.isNotEmpty) ...[
                const TextSpan(text: ' · ', style: TextStyle(color: Colors.white38)),
                TextSpan(text: p.status, style: const TextStyle(color: Colors.white54, fontWeight: FontWeight.normal)),
              ],
            ]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: nameStyle,
          )
        : Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle);

    final header = Row(
      children: [
        folder,
        const SizedBox(width: 8),
        Expanded(child: titleWidget),
        const SizedBox(width: 8),
        if (statusWidget != null) ...[statusWidget, const SizedBox(width: 5)],
        Text(whenText, maxLines: 1, style: small?.copyWith(color: statusColor)),
      ],
    );

    final List<Widget> children;
    if (active != null) {
      final latest = active.question != null ? l.workerAsks(active.question!) : active.latest ?? l.workerStarting;
      final meta = active.model ?? '';
      children = switch (density) {
        ProjectDensity.full => [
            header,
            const SizedBox(height: 4),
            if (active.computer)
              Row(
                children: [
                  const Icon(Icons.desktop_mac_outlined, size: _detailIcon, color: kPresenceWorkerAccent),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      active.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small?.copyWith(color: Colors.white),
                    ),
                  ),
                ],
              )
            else
              Text(
                active.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: small?.copyWith(color: Colors.white),
              ),
            const SizedBox(height: 3),
            fadingWorkerNote(
              latest,
              Text(
                latest,
                key: ValueKey(latest),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: note?.copyWith(color: Colors.white70),
              ),
            ),
            if (meta.isNotEmpty) ...[
              const SizedBox(height: 5),
              Row(
                children: [
                  const Icon(Icons.memory, size: _detailIcon, color: Colors.white38),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small?.copyWith(color: Colors.white38),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ProjectDensity.snug || ProjectDensity.line => [
            header,
            const SizedBox(height: 2),
            Text.rich(
              TextSpan(children: [
                TextSpan(text: active.title, style: const TextStyle(color: Colors.white70)),
                if (meta.isNotEmpty) TextSpan(text: ' · $meta', style: const TextStyle(color: Colors.white38)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: small,
            ),
            const SizedBox(height: 2),
            fadingWorkerNote(
              latest,
              Text(
                latest,
                key: ValueKey(latest),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: small?.copyWith(color: Colors.white60),
              ),
            ),
          ],
      };
    } else {
      children = switch (density) {
        ProjectDensity.full => [
            header,
            if (p.status.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(p.status, maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: Colors.white70)),
            ],
          ],
        ProjectDensity.snug => [
            header,
            if (p.status.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(p.status, maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: Colors.white60)),
            ],
          ],
        ProjectDensity.line => [header],
      };
    }

    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: density == ProjectDensity.full ? 12 : 10, vertical: density.padding),
      decoration: sideCardDecoration(active: active != null),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }

  /// "ahora mismo", "hace 5 min", "hace 2 h", "ayer", "hace 3 días".
  static String ago(AppLocalizations l, DateTime at, DateTime now) {
    final d = now.difference(at);
    if (d.inMinutes < 1) return l.timeJustNow;
    if (d.inHours < 1) return l.timeMinutesAgo(d.inMinutes);
    if (d.inDays < 1) return l.timeHoursAgo(d.inHours);
    return l.timeDaysAgo(d.inDays);
  }
}
