import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../projects/project_views.dart';
import '../store/store.dart';
import '../todos/todos.dart';
import '../workers/workers.dart';
import 'main_view.dart';
import 'project_icons.dart';
import 'project_status_text.dart';
import 'workers_panel.dart';
export 'workers_panel.dart' show ProjectCardExpansion;

typedef ProjectsBoardLayout = ({
  ProjectDensity density,
  int statusMaxLines,
  List<ProjectInfo> left,
  List<ProjectInfo> right,
  int overflow,
});

/// The board floating around the idle orb:
/// - up to two side columns of projects ([Workers.projectsBoard]), using the left column first
///   and spilling cleanly across left and right when needed;
/// - each project permanently shows up to 2 lines of stats (or status when stats are unset) in
///   its collapsed state, stepping down only padding/gaps when tight and expanding smoothly on
///   hover or tap to show the full status, or integrated active worker info while a worker runs;
/// - a temporary strip above the orb ([AdHocWorkersStrip]) for running or recently finished
///   ad-hoc workers that do not belong to a project.
class ProjectsPanel extends StatefulWidget {
  const ProjectsPanel({
    super.key,
    required this.workers,
    this.todos,
    this.projectViews,
    this.onOpenProjectView,
    this.onDismissProjectView,
    this.onTriggerProactive,
    this.generatingProactive,
    this.generatingProactiveProject,
  });

  final Workers workers;
  final Todos? todos;
  final ProjectViews? projectViews;

  /// Called when the user clicks a pending view/report entry on a project card.
  final ValueChanged<ProjectViewItem>? onOpenProjectView;

  /// Called when the user dismisses (`×`) a pending view/report entry on a project card.
  final ValueChanged<ProjectViewItem>? onDismissProjectView;

  /// Optional callback to generate proactive task suggestions exclusively for a single project.
  final ValueChanged<String>? onTriggerProactive;

  /// Whether proactive task suggestions are currently being generated (globally or for a project).
  final ValueListenable<bool>? generatingProactive;

  /// Canonical name of the project currently generating proactive suggestions, or null.
  final ValueListenable<String?>? generatingProactiveProject;

  static const _steps = <(ProjectDensity, int)>[
    (ProjectDensity.full, ProjectCard.collapsedMaxLines),
    (ProjectDensity.snug, ProjectCard.collapsedMaxLines),
    (ProjectDensity.line, ProjectCard.collapsedMaxLines),
  ];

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
                stats: p.stats,
                icon: p.icon,
                todos: p.todos,
                pendingViews: p.pendingViews,
                modified: p.modified,
                worker: w,
                runningWorkers: [w],
              )
          else
            p,
      ];

  /// Distributes [projects] (expanding multi-worker projects into one card per running worker)
  /// across one column (at [ProjectDensity.full] with 2 collapsed lines when all fit) or two
  /// columns (stepping [ProjectDensity.full] → [ProjectDensity.snug] → [ProjectDensity.line]
  /// while keeping 2 collapsed lines permanently until all fit, else capping at two columns of
  /// [ProjectDensity.line] plus [overflow]).
  static ProjectsBoardLayout layout(
    List<ProjectInfo> projects,
    double height,
    TextScaler scaler, {
    bool twoColumns = true,
    double Function(ProjectDensity density)? leftReserved,
  }) {
    final cards = expand(projects);
    if (cards.isEmpty || height <= 0) {
      return (
        density: ProjectDensity.full,
        statusMaxLines: ProjectCard.collapsedMaxLines,
        left: const [],
        right: const [],
        overflow: 0,
      );
    }

    double reserved(ProjectDensity d) => leftReserved?.call(d) ?? 0.0;
    double leftBudget(ProjectDensity d) => math.max(0.0, height - reserved(d));

    double colHeight(List<ProjectInfo> items, ProjectDensity d, int lines) {
      var h = 0.0;
      for (var i = 0; i < items.length; i++) {
        if (i > 0) h += d.gap;
        h += ProjectCard.extent(items[i], ProjectCard.densityOf(items[i], d), scaler, statusMaxLines: lines);
      }
      return h;
    }

    int fittingCount(List<ProjectInfo> items, ProjectDensity d, int lines, double room) {
      var used = 0.0;
      var n = 0;
      for (final p in items) {
        final next = used +
            (n == 0 ? 0 : d.gap) +
            ProjectCard.extent(p, ProjectCard.densityOf(p, d), scaler, statusMaxLines: lines);
        if (next > room) break;
        used = next;
        n++;
      }
      return n;
    }

    if (colHeight(cards, ProjectDensity.full, ProjectCard.collapsedMaxLines) <= leftBudget(ProjectDensity.full)) {
      return (
        density: ProjectDensity.full,
        statusMaxLines: ProjectCard.collapsedMaxLines,
        left: cards,
        right: const [],
        overflow: 0,
      );
    }

    if (twoColumns) {
      for (final (d, lines) in _steps) {
        final res = reserved(d);
        final lb = leftBudget(d);
        if (cards.length == 1) {
          if (colHeight(cards, d, lines) <= lb) {
            return (density: d, statusMaxLines: lines, left: cards, right: const [], overflow: 0);
          }
          if (res > 0 && colHeight(cards, d, lines) <= height) {
            return (density: d, statusMaxLines: lines, left: const [], right: cards, overflow: 0);
          }
          continue;
        }
        int? bestK;
        var bestDiff = double.infinity;
        var bestLeftHeavier = false;
        final minK = res > 0 ? 0 : 1;
        for (var k = minK; k < cards.length; k++) {
          final leftItemsH = colHeight(cards.sublist(0, k), d, lines);
          if (leftItemsH > lb) break;
          final rightH = colHeight(cards.sublist(k), d, lines);
          if (rightH > height) continue;
          final visualLeftH = res + leftItemsH;
          final diff = (visualLeftH - rightH).abs();
          final leftHeavier = visualLeftH >= rightH;
          if (diff < bestDiff - 0.01 || ((diff - bestDiff).abs() <= 0.01 && leftHeavier && !bestLeftHeavier)) {
            bestDiff = diff;
            bestK = k;
            bestLeftHeavier = leftHeavier;
          }
        }
        if (bestK != null) {
          return (
            density: d,
            statusMaxLines: lines,
            left: cards.sublist(0, bestK),
            right: cards.sublist(bestK),
            overflow: 0,
          );
        }
      }
    } else {
      for (final (d, lines) in _steps) {
        if (colHeight(cards, d, lines) <= leftBudget(d)) {
          return (density: d, statusMaxLines: lines, left: cards, right: const [], overflow: 0);
        }
      }
    }

    const d = ProjectDensity.line;
    const lines = ProjectCard.collapsedMaxLines;
    final lb = leftBudget(d);
    if (!twoColumns) {
      final fitAll = fittingCount(cards, d, lines, lb);
      if (fitAll >= cards.length) {
        return (density: d, statusMaxLines: lines, left: cards, right: const [], overflow: 0);
      }
      final count = math.max(1, fittingCount(cards, d, lines, lb - d.gap - ProjectCard.moreExtent(scaler)));
      return (
        density: d,
        statusMaxLines: lines,
        left: cards.sublist(0, count),
        right: const [],
        overflow: cards.length - count,
      );
    }

    final rawLeft = fittingCount(cards, d, lines, lb);
    final leftCount = reserved(d) > 0 ? rawLeft : math.max(1, rawLeft);
    final rem = cards.sublist(leftCount);
    if (rem.isEmpty) {
      return (density: d, statusMaxLines: lines, left: cards.sublist(0, leftCount), right: const [], overflow: 0);
    }
    final rightFitAll = fittingCount(rem, d, lines, height);
    if (rightFitAll >= rem.length) {
      return (density: d, statusMaxLines: lines, left: cards.sublist(0, leftCount), right: rem, overflow: 0);
    }
    final rightRoom = height - d.gap - ProjectCard.moreExtent(scaler);
    final rightCount = fittingCount(rem, d, lines, rightRoom);
    return (
      density: d,
      statusMaxLines: lines,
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
  /// Idle: name, status icon/time, and up to 2 lines of stats/status (~72 px).
  /// Active: name, spinner + elapsed, worker title, 2-line progress note, model (~113 px).
  full(8, 8),

  /// Idle: tighter padding with up to 2 lines of stats/status (~66 px).
  /// Active: name, spinner + elapsed, 1-line title + model, 1-line progress note (~68 px).
  snug(6, 6),

  /// Idle: compact padding while still keeping up to 2 lines of stats/status (~62 px).
  /// Active cards never go below [snug], so active worker progress stays visible.
  line(4, 4);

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

  final _expansion = ProjectCardExpansion();
  late List<ProjectInfo> _projects;
  late List<WorkerInfo> _adHoc;
  late List<TodoItem> _genericTodos;
  Timer? _tick;
  Timer? _fadeOut;
  bool _fadingAdHoc = false;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _load();
    widget.workers.addListener(_changed);
    widget.todos?.addListener(_changed);
    widget.projectViews?.addListener(_changed);
    widget.generatingProactive?.addListener(_onProactiveChanged);
    widget.generatingProactiveProject?.addListener(_onProactiveChanged);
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
    var reload = false;
    if (old.workers != widget.workers) {
      old.workers.removeListener(_changed);
      widget.workers.addListener(_changed);
      reload = true;
    }
    if (old.todos != widget.todos) {
      old.todos?.removeListener(_changed);
      widget.todos?.addListener(_changed);
      reload = true;
    }
    if (old.projectViews != widget.projectViews) {
      old.projectViews?.removeListener(_changed);
      widget.projectViews?.addListener(_changed);
      reload = true;
    }
    if (old.generatingProactive != widget.generatingProactive) {
      old.generatingProactive?.removeListener(_onProactiveChanged);
      widget.generatingProactive?.addListener(_onProactiveChanged);
    }
    if (old.generatingProactiveProject != widget.generatingProactiveProject) {
      old.generatingProactiveProject?.removeListener(_onProactiveChanged);
      widget.generatingProactiveProject?.addListener(_onProactiveChanged);
    }
    if (reload) _load();
  }

  @override
  void dispose() {
    widget.workers.removeListener(_changed);
    widget.todos?.removeListener(_changed);
    widget.projectViews?.removeListener(_changed);
    widget.generatingProactive?.removeListener(_onProactiveChanged);
    widget.generatingProactiveProject?.removeListener(_onProactiveChanged);
    _tick?.cancel();
    _fadeOut?.cancel();
    _expansion.dispose();
    super.dispose();
  }

  void _onProactiveChanged() {
    if (mounted) setState(() {});
  }

  List<WorkerInfo> _fetchAdHoc() => widget.workers.adHocBoard(limit: _mostAdHoc);

  List<TodoItem> _fetchGenericTodos() =>
      widget.todos?.openGeneric() ?? widget.workers.store.listTodos(project: '', includeDone: false);

  void _load() {
    _projects = widget.workers.projectsBoard(limit: _mostProjects);
    _adHoc = _fetchAdHoc();
    _genericTodos = _fetchGenericTodos();
  }

  void _toggleTodo(TodoItem todo) {
    final todos = widget.todos;
    if (todos != null) {
      todos.setDone(todo.id, done: !todo.done);
    } else if (widget.workers.store.setTodoDone(todo.id, done: !todo.done)) {
      _changed();
    }
  }

  void _dismissProjectView(ProjectViewItem view) {
    if (widget.onDismissProjectView != null) {
      widget.onDismissProjectView!(view);
    } else if (widget.projectViews != null) {
      widget.projectViews!.dismiss(view.id);
    } else if (widget.workers.store.dismissProjectView(view.id)) {
      _changed();
    }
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
      _genericTodos = _fetchGenericTodos();
    });
  }

  Widget _column(
    BuildContext context,
    List<ProjectInfo> items,
    ProjectDensity density,
    int statusMaxLines, {
    required EdgeInsets padding,
    required DateTime now,
    List<TodoItem> genericTodos = const [],
    int overflow = 0,
  }) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: padding,
      child: ClipRect(
        child: SingleChildScrollView(
          // Never scrolled by drag: only so an expanded card at the bottom can shift into view
          // via Scrollable.ensureVisible and a taller card is clipped instead of overflowing.
          physics: const NeverScrollableScrollPhysics(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (genericTodos.isNotEmpty) ...[
                GenericTodosCard(
                  key: GenericTodosCard.cardKey,
                  todos: genericTodos,
                  density: density,
                  expansion: _expansion,
                  onToggleTodo: _toggleTodo,
                ),
                if (items.isNotEmpty) SizedBox(height: density.gap),
              ],
              for (final (i, p) in items.indexed) ...[
                if (i > 0) SizedBox(height: density.gap),
                ProjectCard(
                  key: ProjectCard.keyFor(p),
                  project: p,
                  density: ProjectCard.densityOf(p, density),
                  statusMaxLines: statusMaxLines,
                  now: now,
                  expansion: _expansion,
                  onOpenView: widget.onOpenProjectView,
                  onDismissView: _dismissProjectView,
                  onTriggerProactive:
                      widget.onTriggerProactive == null ? null : () => widget.onTriggerProactive!(p.name),
                  proactiveGenerating: (widget.generatingProactive?.value ?? false) &&
                      (widget.generatingProactiveProject?.value?.toLowerCase() == p.name.toLowerCase()),
                  proactiveBusy: widget.generatingProactive?.value ?? false,
                ),
              ],
              if (overflow > 0) ...[
                if (items.isNotEmpty || genericTodos.isNotEmpty) SizedBox(height: density.gap),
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
    if (_projects.isEmpty && _genericTodos.isEmpty && _adHoc.isEmpty && !_fadingAdHoc) {
      return const SizedBox.shrink();
    }
    final now = DateTime.now();
    return LayoutBuilder(
      builder: (context, box) {
        final orb = OrbLayout.of(box.biggest);
        final scaler = MediaQuery.textScalerOf(context);
        final split = orb.showSides && _projects.isNotEmpty
            ? ProjectsPanel.layout(
                _projects,
                math.max(0.0, box.maxHeight - 26),
                scaler,
                leftReserved: _genericTodos.isEmpty
                    ? null
                    : (d) => GenericTodosCard.extent(_genericTodos.length, d, scaler) + d.gap,
              )
            : (
                density: ProjectDensity.full,
                statusMaxLines: ProjectCard.collapsedMaxLines,
                left: const <ProjectInfo>[],
                right: const <ProjectInfo>[],
                overflow: 0,
              );
        return Stack(
          fit: StackFit.expand,
          children: [
            if (orb.showSides && (split.left.isNotEmpty || _genericTodos.isNotEmpty))
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: orb.columnWidth,
                child: _column(
                  context,
                  split.left,
                  split.density,
                  split.statusMaxLines,
                  padding: const EdgeInsets.fromLTRB(14, 14, 10, 12),
                  now: now,
                  genericTodos: _genericTodos,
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
                  split.statusMaxLines,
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

/// A project's card in [ProjectsPanel] or [RemoteProjectsPage], at a [ProjectDensity].
///
/// Idle cards permanently show up to [collapsedMaxLines] (2) lines of [ProjectInfo.stats] when
/// set, otherwise up to [effectiveStatusMaxLines] (2 by default across all densities) lines of
/// [ProjectInfo.status], so metrics stay readable without premature clipping. Hovering (macOS) or
/// tapping smoothly expands the card to show the full [ProjectInfo.status] (with compact
/// [ProjectInfo.stats] above it when both exist) without breaking surrounding layout or scroll.
/// When [expansion] is shared across cards, expanding one card automatically collapses any
/// previously expanded card.
class ProjectCard extends StatefulWidget {
  const ProjectCard({
    super.key,
    required this.project,
    required this.density,
    required this.now,
    this.statusMaxLines,
    this.expansion,
    this.onOpenView,
    this.onDismissView,
    this.onTriggerProactive,
    this.proactiveGenerating = false,
    this.proactiveBusy = false,
  });

  /// Widget keys for the compact stats, full status and pending views blocks inside a card.
  static const expandedStatsKey = ValueKey('project-expanded-stats');
  static const expandedStatusKey = ValueKey('project-expanded-status');
  static const activeTitleKey = ValueKey('project-active-title');
  static const activeNoteKey = ValueKey('project-active-note');
  static const pendingViewsKey = ValueKey('project-pending-views');

  /// Key applied to a clickable pending view/report row at the bottom of a project card.
  static ValueKey<String> viewRowKey(int id) => ValueKey('project-view-row-$id');

  /// Key applied to the discrete `×` dismiss button on a pending view/report row.
  static ValueKey<String> viewDismissKey(int id) => ValueKey('project-view-dismiss-$id');

  /// Maximum pending view rows shown directly on a collapsed card before `+N more`.
  static const maxCollapsedViews = 3;

  /// Key for the discrete per-project proactive lightbulb button on a project card's header.
  static ValueKey<String> proactiveButtonKey(String projectName) =>
      ValueKey('project-proactive-button-$projectName');

  /// Key for the spinner inside this project card's lightbulb button while generating suggestions.
  static ValueKey<String> proactiveSpinnerKey(String projectName) =>
      ValueKey('project-proactive-spinner-$projectName');

  final ProjectInfo project;
  final ProjectDensity density;
  final DateTime now;

  /// Maximum collapsed status lines for idle cards; defaults to [defaultStatusMaxLines].
  final int? statusMaxLines;

  /// Optional shared accordion coordinator; when null, the card manages its own expansion state.
  final ProjectCardExpansion? expansion;

  /// Called when the user taps a pending view/report row to open it as a `show` view.
  final ValueChanged<ProjectViewItem>? onOpenView;

  /// Called when the user taps the discrete `×` button to dismiss a pending view/report row.
  final ValueChanged<ProjectViewItem>? onDismissView;

  /// Optional callback to generate proactive task suggestions exclusively for this project.
  /// When non-null, a discrete lightbulb button is shown at the top-right of the header.
  final VoidCallback? onTriggerProactive;

  /// Whether proactive task suggestions are currently being generated specifically for this project.
  final bool proactiveGenerating;

  /// Whether any proactive task suggestion generation is currently in flight (disables clicks).
  final bool proactiveBusy;

  // The text sizes and line heights, fixed so a card's height can be told before it is laid out.
  static const _nameSize = 14.0, _nameHeight = 1.25;
  static const _smallSize = 12.0, _smallHeight = 1.3, _noteHeight = 1.35;
  static const _icon = 14.0, _detailIcon = 12.0;

  /// Permanent collapsed line budget for idle project cards on macOS and mobile.
  static const collapsedMaxLines = 2;

  /// Default collapsed line budget for an idle project's body at [density].
  static int defaultStatusMaxLines(ProjectDensity density) => collapsedMaxLines;

  int get effectiveStatusMaxLines => statusMaxLines ?? defaultStatusMaxLines(density);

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

  /// The most [p]'s collapsed card can take up at [density] (with up to [statusMaxLines] status lines).
  static double extent(ProjectInfo p, ProjectDensity density, TextScaler scaler, {int? statusMaxLines}) {
    final name = (scaler.scale(_nameSize) * _nameHeight).ceilToDouble();
    final small = (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();
    final notes = (scaler.scale(_smallSize) * _noteHeight * 2).ceilToDouble();
    final baseLines = statusMaxLines ?? defaultStatusMaxLines(density);
    final lines = p.hasStats ? math.min(baseLines, collapsedMaxLines) : baseLines;
    final statusBlock = small * lines;
    final box = 2 + 2 * density.padding;
    final row1 = math.max(name, math.max(_icon, small));
    final pendingCount = p.pendingViews.where((v) => v.isPending).length;
    double viewsBlock({required bool hasAbove, required double topGap}) {
      if (pendingCount == 0) return 0;
      final visible = math.min(pendingCount, maxCollapsedViews);
      final hasMore = pendingCount > maxCollapsedViews;
      final rowH = ProjectViewRow.rowHeight(scaler);
      return (hasAbove ? 11.0 : topGap) +
          visible * rowH +
          (visible > 1 ? (visible - 1) * ProjectViewRow.rowGap : 0.0) +
          (hasMore ? ProjectViewRow.rowGap + small : 0.0);
    }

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
          } +
          viewsBlock(hasAbove: true, topGap: 4.0);
    }
    final hasBody = p.hasStats || p.status.isNotEmpty;
    final bodyGap = density == ProjectDensity.full ? 4.0 : 2.0;
    return box +
        row1 +
        (hasBody ? bodyGap + statusBlock : 0) +
        viewsBlock(hasAbove: hasBody, topGap: bodyGap);
  }

  /// "ahora mismo", "hace 5 min", "hace 2 h", "ayer", "hace 3 días".
  static String ago(AppLocalizations l, DateTime at, DateTime now) {
    final d = now.difference(at);
    if (d.inMinutes < 1) return l.timeJustNow;
    if (d.inHours < 1) return l.timeMinutesAgo(d.inMinutes);
    if (d.inDays < 1) return l.timeHoursAgo(d.inHours);
    return l.timeDaysAgo(d.inDays);
  }

  @override
  State<ProjectCard> createState() => _ProjectCardState();
}

class _ProjectCardState extends State<ProjectCard> {
  static const _expandDuration = Duration(milliseconds: 180);

  ProjectCardExpansion? _localExpansion;
  bool _hovered = false;
  bool _hoverSuppressed = false;
  bool _wasExpanded = false;

  ProjectCardExpansion get _expansion => widget.expansion ?? (_localExpansion ??= ProjectCardExpansion());

  String get _cardId => ProjectCard.keyFor(widget.project).value;

  bool get _wantsExpanded => _expansion.isExpanded(_cardId);

  @override
  void initState() {
    super.initState();
    _expansion.addListener(_onExpansionChanged);
    _wasExpanded = _wantsExpanded;
  }

  @override
  void didUpdateWidget(ProjectCard old) {
    super.didUpdateWidget(old);
    if (old.expansion != widget.expansion) {
      final prev = old.expansion ?? _localExpansion;
      prev?.removeListener(_onExpansionChanged);
      if (widget.expansion != null) {
        _localExpansion?.dispose();
        _localExpansion = null;
      }
      _expansion.addListener(_onExpansionChanged);
    }
    _wasExpanded = _wantsExpanded;
  }

  @override
  void dispose() {
    (widget.expansion ?? _localExpansion)?.removeListener(_onExpansionChanged);
    _localExpansion?.dispose();
    super.dispose();
  }

  void _onExpansionChanged() {
    final nowExpanded = _wantsExpanded;
    if (nowExpanded != _wasExpanded) {
      setState(() => _wasExpanded = nowExpanded);
    }
  }

  void _onEnter(PointerEvent _) {
    _hovered = true;
    if (!_hoverSuppressed) {
      _expansion.hoverEnter(_cardId);
    }
  }

  void _onExit(PointerEvent _) {
    _hovered = false;
    _hoverSuppressed = false;
    _expansion.hoverExit(_cardId);
  }

  void _onTap() {
    final collapsed = _expansion.toggleTap(_cardId);
    _hoverSuppressed = collapsed && _hovered;
  }

  void _ensureVisible() {
    if (!mounted) return;
    scrollCardIntoView(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    final density = widget.density;
    final now = widget.now;
    final w = p.worker;
    final active = ProjectCard._activeWorker(p);
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final defaultText = DefaultTextStyle.of(context).style;
    final small = t.bodySmall?.copyWith(fontSize: ProjectCard._smallSize, height: ProjectCard._smallHeight);
    final note = small?.copyWith(height: ProjectCard._noteHeight);
    final nameStyle =
        t.labelLarge?.copyWith(color: Colors.white, fontSize: ProjectCard._nameSize, height: ProjectCard._nameHeight);
    final hPad = density == ProjectDensity.full ? 12.0 : 10.0;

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
        return (timeColor, ProjectCard.ago(l, w.finished ?? w.started, now), WorkerStatusIcon(status: w.status, color: c));
      }
      return (Colors.white38, ProjectCard.ago(l, p.modified, now), null);
    }();

    final projectIcon = Icon(
      ProjectIcons.resolve(p.icon),
      size: ProjectCard._icon,
      color: (active != null ? kPresenceWorkerAccent : kAccent).withValues(alpha: 0.85),
    );

    final pendingViews = [for (final v in p.pendingViews) if (v.isPending) v];
    final viewTextStyle = small?.copyWith(color: Colors.white.withValues(alpha: 0.9));

    final hasProactiveButton = widget.onTriggerProactive != null;

    Widget buildHeader(Widget titleWidget) => LayoutBuilder(
          builder: (context, hc) {
            final maxWhen = hc.maxWidth.isFinite
                ? (hasProactiveButton
                    ? math.max(36.0, (hc.maxWidth - 24.0) * 0.38)
                    : math.max(56.0, hc.maxWidth * 0.45))
                : double.infinity;
            return Row(
              children: [
                projectIcon,
                const SizedBox(width: 8),
                Expanded(child: titleWidget),
                const SizedBox(width: 6),
                if (statusWidget != null) ...[statusWidget, const SizedBox(width: 5)],
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxWhen),
                  child: Text(
                    whenText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small?.copyWith(color: statusColor),
                  ),
                ),
                if (hasProactiveButton) ...[
                  const SizedBox(width: 4),
                  _ProjectProactiveButton(
                    key: ProjectCard.proactiveButtonKey(p.name),
                    projectName: p.name,
                    generating: widget.proactiveGenerating,
                    busy: widget.proactiveBusy,
                    onTap: widget.onTriggerProactive!,
                  ),
                ],
              ],
            );
          },
        );

    Widget buildPendingViewsSection({required bool showDivider, required bool expanded}) {
      final visible = expanded ? pendingViews : pendingViews.take(ProjectCard.maxCollapsedViews).toList(growable: false);
      final hidden = pendingViews.length - visible.length;
      return Column(
        key: ProjectCard.pendingViewsKey,
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showDivider)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 5),
              child: Divider(height: 1, thickness: 1, color: Colors.white12),
            )
          else
            SizedBox(height: density == ProjectDensity.full ? 4 : 2),
          for (final (i, view) in visible.indexed) ...[
            if (i > 0) const SizedBox(height: ProjectViewRow.rowGap),
            ProjectViewRow(
              key: ProjectCard.viewRowKey(view.id),
              item: view,
              style: viewTextStyle,
              onOpen: widget.onOpenView == null ? null : () => widget.onOpenView!(view),
              onDismiss: widget.onDismissView == null ? null : () => widget.onDismissView!(view),
            ),
          ],
          if (hidden > 0) ...[
            const SizedBox(height: ProjectViewRow.rowGap),
            Text(
              l.workersMore(hidden),
              style: small?.copyWith(color: Colors.white38),
            ),
          ],
        ],
      );
    }

    if (active != null) {
      final header = buildHeader(Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle));
      final latest = active.question != null ? l.workerAsks(active.question!) : active.latest ?? l.workerStarting;
      final meta = active.model ?? '';
      final textDirection = Directionality.of(context);
      final textScaler = MediaQuery.textScalerOf(context);
      final resolvedSmall = defaultText.merge(small);
      final resolvedNote = defaultText.merge(note);
      final titleIcon = active.computer
          ? Icons.desktop_mac_outlined
          : (active.phoneCall ? Icons.phone_in_talk_outlined : null);

      Widget buildActiveTitle({required bool expanded}) {
        final text = Text(
          active.title,
          key: expanded ? ProjectCard.activeTitleKey : null,
          maxLines: expanded ? null : 1,
          overflow: expanded ? null : TextOverflow.ellipsis,
          style: small?.copyWith(color: Colors.white),
        );
        if (titleIcon == null) return text;
        return Row(
          crossAxisAlignment: expanded ? CrossAxisAlignment.start : CrossAxisAlignment.center,
          children: [
            Padding(
              padding: EdgeInsets.only(top: expanded ? 2 : 0),
              child: Icon(titleIcon, size: ProjectCard._detailIcon, color: kPresenceWorkerAccent),
            ),
            const SizedBox(width: 5),
            Expanded(child: text),
          ],
        );
      }

      Widget buildActiveMeta({required bool expanded}) => Row(
            crossAxisAlignment: expanded ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            children: [
              Padding(
                padding: EdgeInsets.only(top: expanded ? 2 : 0),
                child: const Icon(Icons.memory, size: ProjectCard._detailIcon, color: Colors.white38),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  meta,
                  maxLines: expanded ? null : 1,
                  overflow: expanded ? null : TextOverflow.ellipsis,
                  style: small?.copyWith(color: Colors.white38),
                ),
              ),
            ],
          );

      return LayoutBuilder(
        builder: (context, box) {
          final contentWidth = math.max(0.0, box.maxWidth - 2 - 2 * hPad);
          final titleWidth = titleIcon != null
              ? math.max(0.0, contentWidth - ProjectCard._detailIcon - 5)
              : contentWidth;
          final metaWidth = math.max(0.0, contentWidth - ProjectCard._detailIcon - 6);
          final textOverflows = switch (density) {
            ProjectDensity.full => textExceedsMaxLines(
                  active.title,
                  style: resolvedSmall,
                  maxLines: 1,
                  maxWidth: titleWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ) ||
                textExceedsMaxLines(
                  latest,
                  style: resolvedNote,
                  maxLines: 2,
                  maxWidth: contentWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ) ||
                (meta.isNotEmpty &&
                    textExceedsMaxLines(
                      meta,
                      style: resolvedSmall,
                      maxLines: 1,
                      maxWidth: metaWidth,
                      textDirection: textDirection,
                      textScaler: textScaler,
                    )),
            ProjectDensity.snug || ProjectDensity.line => textExceedsMaxLines(
                  meta.isNotEmpty ? '${active.title} · $meta' : active.title,
                  style: resolvedSmall,
                  maxLines: 1,
                  maxWidth: contentWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ) ||
                textExceedsMaxLines(
                  latest,
                  style: resolvedSmall,
                  maxLines: 1,
                  maxWidth: contentWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ),
          };
          final canExpandActive = pendingViews.length > ProjectCard.maxCollapsedViews || textOverflows;
          final expandedActive = canExpandActive && _wantsExpanded;

          final children = expandedActive
              ? <Widget>[
                  header,
                  const SizedBox(height: 4),
                  buildActiveTitle(expanded: true),
                  const SizedBox(height: 4),
                  Text(
                    latest,
                    key: ProjectCard.activeNoteKey,
                    style: note?.copyWith(color: Colors.white.withValues(alpha: 0.85)),
                  ),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    buildActiveMeta(expanded: true),
                  ],
                  if (pendingViews.isNotEmpty) buildPendingViewsSection(showDivider: true, expanded: true),
                ]
              : switch (density) {
                  ProjectDensity.full => <Widget>[
                      header,
                      const SizedBox(height: 4),
                      buildActiveTitle(expanded: false),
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
                        buildActiveMeta(expanded: false),
                      ],
                      if (pendingViews.isNotEmpty) buildPendingViewsSection(showDivider: true, expanded: false),
                    ],
                  ProjectDensity.snug || ProjectDensity.line => <Widget>[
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
                      if (pendingViews.isNotEmpty) buildPendingViewsSection(showDivider: true, expanded: false),
                    ],
                };

          final card = AnimatedContainer(
            duration: _expandDuration,
            curve: Curves.easeOutCubic,
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: density.padding),
            decoration: sideCardDecoration(active: true, highlighted: expandedActive),
            child: AnimatedSize(
              duration: _expandDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topLeft,
              onEnd: () {
                if (expandedActive) _ensureVisible();
              },
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: children,
              ),
            ),
          );

          return MouseRegion(
            cursor: canExpandActive ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: canExpandActive ? _onEnter : null,
            onExit: canExpandActive || _hovered || _hoverSuppressed ? _onExit : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: canExpandActive ? _onTap : null,
              child: card,
            ),
          );
        },
      );
    }

    // Idle project card: permanently shows up to 2 lines of stats when present, else up to 2 lines
    // of status; expanding via hover/tap reveals full status (with compact stats above it when both
    // exist) and any open to-dos for this project with interactive checkboxes.
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final collapsedLines = widget.effectiveStatusMaxLines;
    final stats = p.stats?.trim() ?? '';
    final hasStats = stats.isNotEmpty;
    final hasDistinctStatus = p.status.isNotEmpty && p.status.trim() != stats;
    final collapsedText = hasStats ? stats : p.status;
    final collapsedLimit = hasStats ? math.min(collapsedLines, ProjectCard.collapsedMaxLines) : collapsedLines;
    final statusStyle = small?.copyWith(
      color: density == ProjectDensity.full ? Colors.white70 : Colors.white60,
    );
    final compactStatsStyle = small?.copyWith(
      fontSize: 11.0,
      height: 1.25,
      color: Colors.white60,
    );
    final expandedStatusStyle = small?.copyWith(color: Colors.white.withValues(alpha: 0.85));
    final resolvedStatus = defaultText.merge(statusStyle);

    Widget buildExpandedBody() => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasStats && hasDistinctStatus) ...[
              ProjectStatusText(
                stats,
                key: ProjectCard.expandedStatsKey,
                style: compactStatsStyle,
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 5),
                child: Divider(height: 1, thickness: 1, color: Colors.white12),
              ),
              ProjectStatusText(
                p.status,
                key: ProjectCard.expandedStatusKey,
                style: expandedStatusStyle,
              ),
            ] else if (collapsedText.isNotEmpty)
              ProjectStatusText(collapsedText, style: statusStyle),
          ],
        );

    return LayoutBuilder(
      builder: (context, box) {
        final contentWidth = math.max(0.0, box.maxWidth - 2 - 2 * hPad);
        final canExpand = pendingViews.length > ProjectCard.maxCollapsedViews ||
            (collapsedText.isNotEmpty &&
                ((hasStats && hasDistinctStatus) ||
                    ProjectStatusMarkup.exceedsMaxLines(
                      collapsedText,
                      style: resolvedStatus,
                      maxLines: collapsedLimit,
                      maxWidth: contentWidth,
                      textDirection: textDirection,
                      textScaler: textScaler,
                    )));
        final expanded = canExpand && _wantsExpanded;

        final header = buildHeader(Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle));
        final children = [
          header,
          if (collapsedText.isNotEmpty)
            AnimatedSize(
              duration: _expandDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topLeft,
              onEnd: () {
                if (expanded) _ensureVisible();
              },
              child: Padding(
                padding: EdgeInsets.only(top: density == ProjectDensity.full ? 4 : 2),
                child: SizedBox(
                  width: double.infinity,
                  child: expanded
                      ? buildExpandedBody()
                      : ProjectStatusText(
                          collapsedText,
                          style: statusStyle,
                          maxLines: collapsedLimit,
                        ),
                ),
              ),
            ),
          if (pendingViews.isNotEmpty)
            buildPendingViewsSection(showDivider: collapsedText.isNotEmpty, expanded: expanded),
        ];

        return MouseRegion(
          cursor: canExpand ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: canExpand ? _onEnter : null,
          onExit: canExpand || _hovered || _hoverSuppressed ? _onExit : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: canExpand ? _onTap : null,
            child: AnimatedContainer(
              duration: _expandDuration,
              curve: Curves.easeOutCubic,
              width: double.infinity,
              padding: EdgeInsets.symmetric(horizontal: hPad, vertical: density.padding),
              decoration: sideCardDecoration(active: false, highlighted: expanded),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: children,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Discrete header lightbulb button on a [ProjectCard] to trigger proactive suggestions
/// exclusively for that project. Excluded from keyboard focus (never interferes with Space) and
/// absorbs taps so clicking it never expands or collapses the enclosing card.
class _ProjectProactiveButton extends StatefulWidget {
  const _ProjectProactiveButton({
    super.key,
    required this.projectName,
    required this.generating,
    required this.busy,
    required this.onTap,
  });

  final String projectName;
  final bool generating;
  final bool busy;
  final VoidCallback onTap;

  @override
  State<_ProjectProactiveButton> createState() => _ProjectProactiveButtonState();
}

class _ProjectProactiveButtonState extends State<_ProjectProactiveButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final enabled = !widget.generating && !widget.busy;
    final tooltip = widget.generating
        ? l.proactiveProjectTriggerGenerating(widget.projectName)
        : (widget.busy ? l.proactiveTriggerGenerating : l.proactiveProjectTriggerTooltip(widget.projectName));

    return ExcludeFocus(
      child: Tooltip(
        message: tooltip,
        waitDuration: const Duration(milliseconds: 500),
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            // Absorb taps even while busy so clicks never toggle card expand/collapse.
            onTap: enabled ? widget.onTap : () {},
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 20,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: enabled && _hovered ? kAccent.withValues(alpha: 0.16) : Colors.transparent,
                borderRadius: BorderRadius.circular(5),
              ),
              child: widget.generating
                  ? SizedBox.square(
                      dimension: 16,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox.square(
                            dimension: 15,
                            child: CircularProgressIndicator(
                              key: ProjectCard.proactiveSpinnerKey(widget.projectName),
                              strokeWidth: 1.5,
                              color: kAccent,
                            ),
                          ),
                          const Icon(
                            Icons.tips_and_updates_outlined,
                            size: 9,
                            color: kAccent,
                          ),
                        ],
                      ),
                    )
                  : Icon(
                      Icons.tips_and_updates_outlined,
                      size: 13,
                      color: enabled ? (_hovered ? kAccent : Colors.white38) : Colors.white24,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact pill badge displaying the count of open to-dos next to a card title.
///
/// Uses Minerva's warning amber ([ProjectStatusMarkup.amber]) as a solid pill with dark text so
/// pending to-dos stand out immediately across both idle and active cards (macOS and mobile).
/// Compact single-line pending view/report entry at the bottom of a [ProjectCard].
///
/// Tapping the row opens the persisted `show` view; tapping the discrete `×` dismisses it.
/// Both gestures absorb taps so neither expands or collapses the enclosing card.
class ProjectViewRow extends StatefulWidget {
  const ProjectViewRow({
    super.key,
    required this.item,
    this.style,
    this.onOpen,
    this.onDismiss,
  });

  static const iconSize = 12.0;
  static const dismissSize = 18.0;
  static const verticalPad = 2.0;
  static const rowGap = 3.0;

  static double rowHeight(TextScaler scaler) =>
      math.max(dismissSize, (scaler.scale(ProjectCard._smallSize) * ProjectCard._smallHeight).ceilToDouble()) +
      2 * verticalPad;

  final ProjectViewItem item;
  final TextStyle? style;
  final VoidCallback? onOpen;
  final VoidCallback? onDismiss;

  @override
  State<ProjectViewRow> createState() => _ProjectViewRowState();
}

class _ProjectViewRowState extends State<ProjectViewRow> {
  bool _hovered = false;
  bool _dismissHovered = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final openable = widget.onOpen != null;
    final dismissible = widget.onDismiss != null;

    return ExcludeFocus(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Tooltip(
              message: l.projectViewOpenTooltip,
              waitDuration: const Duration(milliseconds: 500),
              child: MouseRegion(
                cursor: openable ? SystemMouseCursors.click : MouseCursor.defer,
                onEnter: openable ? (_) => setState(() => _hovered = true) : null,
                onExit: openable ? (_) => setState(() => _hovered = false) : null,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: openable ? widget.onOpen : () {},
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: ProjectViewRow.verticalPad),
                    decoration: BoxDecoration(
                      color: _hovered ? kAccent.withValues(alpha: 0.14) : Colors.transparent,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.description_outlined,
                          size: ProjectViewRow.iconSize,
                          color: _hovered ? kAccent : kAccent.withValues(alpha: 0.78),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            widget.item.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: widget.style?.copyWith(
                              color: _hovered ? Colors.white : widget.style?.color,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (dismissible) ...[
            const SizedBox(width: 2),
            Tooltip(
              message: l.projectViewDismissTooltip,
              waitDuration: const Duration(milliseconds: 400),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                onEnter: (_) => setState(() => _dismissHovered = true),
                onExit: (_) => setState(() => _dismissHovered = false),
                child: GestureDetector(
                  key: ProjectCard.viewDismissKey(widget.item.id),
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onDismiss,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    width: ProjectViewRow.dismissSize,
                    height: ProjectViewRow.dismissSize,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _dismissHovered ? Colors.white.withValues(alpha: 0.12) : Colors.transparent,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Icon(
                      Icons.close_rounded,
                      size: 12,
                      color: _dismissHovered ? Colors.white70 : Colors.white38,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class TodoCountBadge extends StatelessWidget {
  const TodoCountBadge({super.key, required this.count});

  /// High-contrast alert fill matching Minerva's warning amber (`#FBBF24`).
  static const Color backgroundColor = ProjectStatusMarkup.amber;

  /// Dark foreground matching Minerva's card surface (`#141019`) for >11:1 contrast on amber.
  static const Color foregroundColor = Color(0xFF141019);

  final int count;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '$count',
        maxLines: 1,
        style: const TextStyle(
          color: foregroundColor,
          fontSize: 10.5,
          height: 1.15,
          fontWeight: FontWeight.w700,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// Interactive checkbox row for a single to-do item. Tapping toggles the item without collapsing
/// an enclosing accordion card.
class TodoCheckRow extends StatefulWidget {
  const TodoCheckRow({
    super.key,
    required this.todo,
    this.style,
    this.maxLines,
    this.onToggle,
  });

  static const iconSize = 14.0;
  static const verticalPad = 1.0;

  static ValueKey<String> keyFor(int id) => ValueKey('todo-item-$id');
  static ValueKey<String> checkboxKeyFor(int id) => ValueKey('todo-check-$id');

  final TodoItem todo;
  final TextStyle? style;
  final int? maxLines;
  final ValueChanged<TodoItem>? onToggle;

  @override
  State<TodoCheckRow> createState() => _TodoCheckRowState();
}

class _TodoCheckRowState extends State<TodoCheckRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = widget.todo;
    final interactive = widget.onToggle != null;
    final borderColor = t.done || _hovered ? kAccent : Colors.white38;
    final fillColor = t.done
        ? kAccent.withValues(alpha: 0.28)
        : (_hovered ? kAccent.withValues(alpha: 0.14) : Colors.transparent);

    return Semantics(
      button: interactive,
      checked: t.done,
      label: '${l.todoMarkDone}: ${t.text}',
      child: MouseRegion(
        cursor: interactive ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: interactive ? (_) => setState(() => _hovered = true) : null,
        onExit: interactive ? (_) => setState(() => _hovered = false) : null,
        child: GestureDetector(
          key: TodoCheckRow.checkboxKeyFor(t.id),
          behavior: HitTestBehavior.opaque,
          onTap: interactive ? () => widget.onToggle!(t) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: TodoCheckRow.verticalPad),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    width: TodoCheckRow.iconSize,
                    height: TodoCheckRow.iconSize,
                    decoration: BoxDecoration(
                      color: fillColor,
                      borderRadius: BorderRadius.circular(3.5),
                      border: Border.all(color: borderColor, width: 1.2),
                    ),
                    child: t.done || _hovered
                        ? Icon(
                            Icons.check_rounded,
                            size: 10,
                            color: t.done ? const Color(0xFFE7DAFF) : kAccent.withValues(alpha: 0.75),
                          )
                        : null,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    t.text,
                    maxLines: widget.maxLines,
                    overflow: widget.maxLines == null ? null : TextOverflow.ellipsis,
                    style: widget.style?.copyWith(
                      decoration: t.done ? TextDecoration.lineThrough : null,
                      color: t.done ? Colors.white38 : widget.style?.color,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact card for generic to-dos (`project == ''`), shown only when at least one open generic
/// to-do exists. Displays interactive checkboxes and expands on hover/tap when more than
/// [maxCollapsedItems] items exist.
class GenericTodosCard extends StatefulWidget {
  const GenericTodosCard({
    super.key,
    required this.todos,
    required this.density,
    this.maxCollapsedItems = defaultCollapsedItems,
    this.expansion,
    this.onToggleTodo,
  });

  static const cardKey = ValueKey('generic-todos-card');
  static const badgeKey = ValueKey('generic-todos-badge');
  static const _cardId = '__generic_todos__';
  static const defaultCollapsedItems = 3;
  static const _itemGap = 3.0;

  final List<TodoItem> todos;
  final ProjectDensity density;

  /// Maximum rows shown when collapsed (null shows every item wrapped with no collapse).
  final int? maxCollapsedItems;
  final ProjectCardExpansion? expansion;
  final ValueChanged<TodoItem>? onToggleTodo;

  /// Exact collapsed height for [count] open generic to-dos at [density], used by [ProjectsPanel.layout].
  static double extent(
    int count,
    ProjectDensity density,
    TextScaler scaler, {
    int maxCollapsedItems = defaultCollapsedItems,
  }) {
    if (count <= 0) return 0;
    final name = (scaler.scale(ProjectCard._nameSize) * ProjectCard._nameHeight).ceilToDouble();
    final small = (scaler.scale(ProjectCard._smallSize) * ProjectCard._smallHeight).ceilToDouble();
    final box = 2 + 2 * density.padding;
    final row1 = math.max(name, math.max(ProjectCard._icon, small));
    final bodyGap = density == ProjectDensity.full ? 4.0 : 2.0;
    final shown = math.min(count, maxCollapsedItems);
    final rowH = math.max(TodoCheckRow.iconSize + 1, small) + 2 * TodoCheckRow.verticalPad;
    final itemsH = shown * rowH + (shown > 1 ? (shown - 1) * _itemGap : 0);
    final moreH = count > maxCollapsedItems ? (_itemGap + small) : 0.0;
    return box + row1 + bodyGap + itemsH + moreH;
  }

  @override
  State<GenericTodosCard> createState() => _GenericTodosCardState();
}

class _GenericTodosCardState extends State<GenericTodosCard> {
  static const _expandDuration = Duration(milliseconds: 180);

  ProjectCardExpansion? _localExpansion;
  bool _hovered = false;
  bool _hoverSuppressed = false;
  bool _wasExpanded = false;

  ProjectCardExpansion get _expansion => widget.expansion ?? (_localExpansion ??= ProjectCardExpansion());
  bool get _wantsExpanded => _expansion.isExpanded(GenericTodosCard._cardId);

  @override
  void initState() {
    super.initState();
    _expansion.addListener(_onExpansionChanged);
    _wasExpanded = _wantsExpanded;
  }

  @override
  void didUpdateWidget(GenericTodosCard old) {
    super.didUpdateWidget(old);
    if (old.expansion != widget.expansion) {
      final prev = old.expansion ?? _localExpansion;
      prev?.removeListener(_onExpansionChanged);
      if (widget.expansion != null) {
        _localExpansion?.dispose();
        _localExpansion = null;
      }
      _expansion.addListener(_onExpansionChanged);
    }
    _wasExpanded = _wantsExpanded;
  }

  @override
  void dispose() {
    (widget.expansion ?? _localExpansion)?.removeListener(_onExpansionChanged);
    _localExpansion?.dispose();
    super.dispose();
  }

  void _onExpansionChanged() {
    final nowExpanded = _wantsExpanded;
    if (nowExpanded != _wasExpanded) {
      setState(() => _wasExpanded = nowExpanded);
    }
  }

  void _onEnter(PointerEvent _) {
    _hovered = true;
    if (!_hoverSuppressed) {
      _expansion.hoverEnter(GenericTodosCard._cardId);
    }
  }

  void _onExit(PointerEvent _) {
    _hovered = false;
    _hoverSuppressed = false;
    _expansion.hoverExit(GenericTodosCard._cardId);
  }

  void _onTap() {
    final collapsed = _expansion.toggleTap(GenericTodosCard._cardId);
    _hoverSuppressed = collapsed && _hovered;
  }

  @override
  Widget build(BuildContext context) {
    final openTodos = [for (final t in widget.todos) if (!t.done) t];
    if (openTodos.isEmpty) return const SizedBox.shrink();

    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final density = widget.density;
    final hPad = density == ProjectDensity.full ? 12.0 : 10.0;
    final small = t.bodySmall?.copyWith(fontSize: ProjectCard._smallSize, height: ProjectCard._smallHeight);
    final nameStyle =
        t.labelLarge?.copyWith(color: Colors.white, fontSize: ProjectCard._nameSize, height: ProjectCard._nameHeight);
    final itemStyle = small?.copyWith(color: Colors.white.withValues(alpha: 0.9));
    final cap = widget.maxCollapsedItems;
    final defaultText = DefaultTextStyle.of(context).style;
    final resolvedItemStyle = defaultText.merge(itemStyle);
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);

    bool anyCollapsedOverflow(double maxTextWidth) {
      if (cap == null || maxTextWidth <= 0) return false;
      for (final todo in openTodos.take(cap)) {
        final tp = TextPainter(
          text: TextSpan(text: todo.text, style: resolvedItemStyle),
          maxLines: 1,
          textDirection: textDirection,
          textScaler: textScaler,
        )..layout(maxWidth: maxTextWidth);
        if (tp.didExceedMaxLines) return true;
      }
      return false;
    }

    return LayoutBuilder(
      builder: (context, box) {
        final textWidth = math.max(0.0, box.maxWidth - 2 - 2 * hPad - TodoCheckRow.iconSize - 7);
        final canExpand = cap != null && (openTodos.length > cap || anyCollapsedOverflow(textWidth));
        final expanded = canExpand && _wantsExpanded;
        final visible = (cap == null || expanded) ? openTodos : openTodos.take(cap).toList();
        final extra = openTodos.length - visible.length;

        final card = AnimatedContainer(
          duration: _expandDuration,
          curve: Curves.easeOutCubic,
          width: double.infinity,
          padding: EdgeInsets.symmetric(horizontal: hPad, vertical: density.padding),
          decoration: sideCardDecoration(active: false, highlighted: expanded),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.checklist_rounded, size: ProjectCard._icon, color: kAccent.withValues(alpha: 0.9)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(l.todosTitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle),
                        ),
                        const SizedBox(width: 6),
                        TodoCountBadge(key: GenericTodosCard.badgeKey, count: openTodos.length),
                      ],
                    ),
                  ),
                ],
              ),
              SizedBox(height: density == ProjectDensity.full ? 4 : 2),
              AnimatedSize(
                duration: _expandDuration,
                curve: Curves.easeOutCubic,
                alignment: Alignment.topLeft,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (i, todo) in visible.indexed) ...[
                      if (i > 0) const SizedBox(height: GenericTodosCard._itemGap),
                      TodoCheckRow(
                        key: TodoCheckRow.keyFor(todo.id),
                        todo: todo,
                        style: itemStyle,
                        maxLines: cap == null || expanded ? null : 1,
                        onToggle: widget.onToggleTodo,
                      ),
                    ],
                    if (extra > 0) ...[
                      const SizedBox(height: GenericTodosCard._itemGap),
                      Text(
                        l.workersMore(extra),
                        maxLines: 1,
                        style: small?.copyWith(color: Colors.white38),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );

        if (!canExpand) return card;
        return MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: _onEnter,
          onExit: _onExit,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _onTap,
            child: card,
          ),
        );
      },
    );
  }
}
