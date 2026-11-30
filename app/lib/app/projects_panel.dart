import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../workers/workers.dart';
import 'main_view.dart';
import 'workers_panel.dart';

/// The projects, cards floating in a column at the left of the orb, the most recently active
/// first ([Workers.projectsBoard]): each one's name and how it is going, from its latest worker
/// (status, when, its title and latest note), else its README's first line and when its folder
/// last changed. Never scrolled: the cards get denser until they all fit ([ProjectDensity]),
/// and only past that are the least recent left out; nothing while there are none.
class ProjectsPanel extends StatefulWidget {
  const ProjectsPanel({super.key, required this.workers});

  final Workers workers;

  /// The roomiest density at which all of [projects] fit in [height], and how many show at it:
  /// all, unless even one-line rows don't fit (then as many whole cards as fit, at least one).
  static (ProjectDensity, int) layout(List<ProjectInfo> projects, double height, TextScaler scaler) {
    int fitting(ProjectDensity d) {
      var used = 0.0;
      var n = 0;
      for (final p in projects) {
        final next = used + (n == 0 ? 0 : d.gap) + ProjectCard.extent(p, ProjectCard.densityOf(p, d), scaler);
        if (next > height) break;
        used = next;
        n++;
      }
      return n;
    }

    var d = ProjectDensity.full;
    while (d != ProjectDensity.line && fitting(d) < projects.length) {
      d = ProjectDensity.values[d.index + 1];
    }
    return (d, math.max(1, math.min(fitting(d), projects.length)));
  }

  @override
  State<ProjectsPanel> createState() => _ProjectsPanelState();
}

/// How much a project card says, from the most to the least.
enum ProjectDensity {
  /// Its name, its worker's status and time, title and latest note (2 lines); else its README's
  /// first line (2 lines) and when it changed. About 100 px.
  full(8, 8),

  /// Its name with the status icon and time on the right, and one line under it: the worker's
  /// latest note (else its title) or the README's first line. About 50 px.
  snug(6, 6),

  /// Just the name with the status icon and time on the right. About 30 px. A running worker's
  /// card never goes below [snug], so what it is at stays readable.
  line(5, 4);

  const ProjectDensity(this.padding, this.gap);

  /// A card's top and bottom padding.
  final double padding;

  /// The room between two cards.
  final double gap;
}

class _ProjectsPanelState extends State<ProjectsPanel> {
  /// The most projects asked for; fewer show when not even their one-line rows fit.
  static const _most = 30;

  /// How often (in ticks) the folders are looked at again; workers' changes come at once.
  static const _reload = 30;

  late List<ProjectInfo> _shown;

  /// Ticks a running worker's time, and every [_reload] ticks reloads the projects.
  Timer? _tick;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _shown = _board();
    widget.workers.addListener(_changed);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (++_ticks % _reload == 0) {
        _changed();
      } else if (_shown.any((p) => p.worker?.running ?? false)) {
        setState(() {});
      }
    });
  }

  @override
  void didUpdateWidget(ProjectsPanel old) {
    super.didUpdateWidget(old);
    if (old.workers != widget.workers) {
      old.workers.removeListener(_changed);
      widget.workers.addListener(_changed);
      _shown = _board();
    }
  }

  @override
  void dispose() {
    widget.workers.removeListener(_changed);
    _tick?.cancel();
    super.dispose();
  }

  List<ProjectInfo> _board() => widget.workers.projectsBoard(limit: _most);

  void _changed() => setState(() => _shown = _board());

  @override
  Widget build(BuildContext context) {
    if (_shown.isEmpty) return const SizedBox.shrink();
    final now = DateTime.now();
    return SizedBox(
      width: sidePanelWidth(context),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 12, 12),
        child: LayoutBuilder(
          builder: (context, box) {
            final (density, count) = ProjectsPanel.layout(_shown, box.maxHeight, MediaQuery.textScalerOf(context));
            return ClipRect(
              child: SingleChildScrollView(
                // Never scrolled: only so a card taller than counted is cut off, not overflowing.
                physics: const NeverScrollableScrollPhysics(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final (i, p) in _shown.take(count).indexed) ...[
                      if (i > 0) SizedBox(height: density.gap),
                      ProjectCard(
                          key: ValueKey(p.name), project: p, density: ProjectCard.densityOf(p, density), now: now),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// A project's card in the [ProjectsPanel], at a [ProjectDensity].
class ProjectCard extends StatelessWidget {
  const ProjectCard({super.key, required this.project, required this.density, required this.now});

  final ProjectInfo project;
  final ProjectDensity density;
  final DateTime now;

  // The text sizes and line heights, fixed so a card's height can be told before it is laid out.
  static const _nameSize = 14.0, _nameHeight = 1.25;
  static const _smallSize = 12.0, _smallHeight = 1.3, _noteHeight = 1.35;
  static const _icon = 14.0;

  /// The density [p]'s card shows at in a panel at [density]: a running worker's never below
  /// [ProjectDensity.snug].
  static ProjectDensity densityOf(ProjectInfo p, ProjectDensity density) =>
      density == ProjectDensity.line && (p.worker?.running ?? false) ? ProjectDensity.snug : density;

  /// The most [p]'s card can take up at [density] (a two-line note counted as two lines).
  static double extent(ProjectInfo p, ProjectDensity density, TextScaler scaler) {
    // A paragraph's height is rounded up to a whole pixel.
    final name = (scaler.scale(_nameSize) * _nameHeight).ceilToDouble();
    final small = (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();
    final notes = (scaler.scale(_smallSize) * _noteHeight * 2).ceilToDouble();
    final w = p.worker;
    // The border's pixel above and below, and the padding.
    final box = 2 + 2 * density.padding;
    return box +
        switch (density) {
          ProjectDensity.full => name +
              (w != null
                  ? 4 + math.max(_icon, small) + 3 + small + (w.latest != null ? 2 + notes : 0)
                  : (p.summary.isNotEmpty ? 4 + notes + 3 : 4) + small),
          ProjectDensity.snug => math.max(name, math.max(_icon, small)) + (_second(p).isNotEmpty ? 2 + small : 0),
          ProjectDensity.line => math.max(name, math.max(_icon, small)),
        };
  }

  /// The line under the name of a [ProjectDensity.snug] card.
  static String _second(ProjectInfo p) => switch (p.worker) {
        final w? => w.latest ?? w.title,
        null => p.summary,
      };

  @override
  Widget build(BuildContext context) {
    final p = project;
    final w = p.worker;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final small = t.bodySmall?.copyWith(fontSize: _smallSize, height: _smallHeight);
    final note = small?.copyWith(height: _noteHeight);
    final (status, color) = w == null ? ('', Colors.white38) : workerStatusLook(l, w.status);
    final when = w == null
        ? ago(l, p.modified, now)
        : w.running
            ? workerDuration(w.elapsed(now))
            : ago(l, w.finished ?? w.started, now);
    final name = Expanded(
      child: Text(p.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: t.labelLarge?.copyWith(color: Colors.white, fontSize: _nameSize, height: _nameHeight)),
    );
    final folder = Icon(Icons.folder_outlined, size: _icon, color: kAccent.withValues(alpha: 0.8));
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: density == ProjectDensity.full ? 12 : 10, vertical: density.padding),
      decoration: sideCardDecoration(active: w?.running ?? false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: switch (density) {
          ProjectDensity.full => [
              Row(children: [folder, const SizedBox(width: 8), name]),
              if (w != null) ...[
                const SizedBox(height: 4),
                Row(
                  children: [
                    WorkerStatusIcon(status: w.status, color: color),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text('$status · $when',
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: color)),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(w.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: Colors.white70)),
                if (w.latest case final latest?) ...[
                  const SizedBox(height: 2),
                  Text(latest,
                      maxLines: 2, overflow: TextOverflow.ellipsis, style: note?.copyWith(color: Colors.white54)),
                ],
              ] else ...[
                if (p.summary.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(p.summary,
                      maxLines: 2, overflow: TextOverflow.ellipsis, style: note?.copyWith(color: Colors.white70)),
                ],
                SizedBox(height: p.summary.isNotEmpty ? 3 : 4),
                Text(l.projectEdited(when), style: small?.copyWith(color: Colors.white38)),
              ],
            ],
          ProjectDensity.snug || ProjectDensity.line => [
              Row(
                children: [
                  folder,
                  const SizedBox(width: 8),
                  name,
                  const SizedBox(width: 8),
                  if (w != null) ...[WorkerStatusIcon(status: w.status, color: color), const SizedBox(width: 5)],
                  Text(when, maxLines: 1, style: small?.copyWith(color: color)),
                ],
              ),
              if (density == ProjectDensity.snug && _second(p).isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(_second(p),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: Colors.white60)),
              ],
            ],
        },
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
