import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../workers/workers.dart';
import 'main_view.dart';
import 'project_icons.dart';
import 'project_status_text.dart';
import 'workers_panel.dart';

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
  const ProjectsPanel({super.key, required this.workers});

  final Workers workers;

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

    if (colHeight(cards, ProjectDensity.full, ProjectCard.collapsedMaxLines) <= height) {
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
        if (cards.length == 1) {
          if (colHeight(cards, d, lines) <= height) {
            return (density: d, statusMaxLines: lines, left: cards, right: const [], overflow: 0);
          }
          continue;
        }
        int? bestK;
        var bestDiff = double.infinity;
        var bestLeftHeavier = false;
        for (var k = 1; k < cards.length; k++) {
          final leftH = colHeight(cards.sublist(0, k), d, lines);
          if (leftH > height) break;
          final rightH = colHeight(cards.sublist(k), d, lines);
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
            statusMaxLines: lines,
            left: cards.sublist(0, bestK),
            right: cards.sublist(bestK),
            overflow: 0,
          );
        }
      }
    } else {
      for (final (d, lines) in _steps) {
        if (colHeight(cards, d, lines) <= height) {
          return (density: d, statusMaxLines: lines, left: cards, right: const [], overflow: 0);
        }
      }
    }

    const d = ProjectDensity.line;
    const lines = ProjectCard.collapsedMaxLines;
    if (!twoColumns) {
      final fitAll = fittingCount(cards, d, lines, height);
      if (fitAll >= cards.length) {
        return (density: d, statusMaxLines: lines, left: cards, right: const [], overflow: 0);
      }
      final count = math.max(1, fittingCount(cards, d, lines, height - d.gap - ProjectCard.moreExtent(scaler)));
      return (
        density: d,
        statusMaxLines: lines,
        left: cards.sublist(0, count),
        right: const [],
        overflow: cards.length - count,
      );
    }

    final leftCount = math.max(1, fittingCount(cards, d, lines, height));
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
    _expansion.dispose();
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
    ProjectDensity density,
    int statusMaxLines, {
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
          // Never scrolled by drag: only so an expanded card at the bottom can shift into view
          // via Scrollable.ensureVisible and a taller card is clipped instead of overflowing.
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
                  statusMaxLines: statusMaxLines,
                  now: now,
                  expansion: _expansion,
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
                  split.statusMaxLines,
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

/// Coordinates accordion-style expansion across a group of [ProjectCard]s so at most one card
/// is expanded (via hover or tap/click) at any time.
class ProjectCardExpansion extends ChangeNotifier {
  String? _id;
  bool _pinned = false;

  /// Identifier of the currently expanded card, or null when all cards are collapsed.
  String? get expandedId => _id;

  /// Whether the currently expanded card is pinned by tap/click (rather than hover-only).
  bool get isPinned => _pinned;

  bool isExpanded(String id) => _id == id;

  void hoverEnter(String id) {
    if (_id == id) return;
    _id = id;
    _pinned = false;
    notifyListeners();
  }

  void hoverExit(String id) {
    if (_id == id && !_pinned) {
      _id = null;
      notifyListeners();
    }
  }

  /// Toggles pin for [id]. Returns true when this tap collapsed [id] (so the card can suppress
  /// immediate hover re-expansion until the pointer leaves).
  bool toggleTap(String id) {
    if (_id == id && _pinned) {
      _id = null;
      _pinned = false;
      notifyListeners();
      return true;
    }
    _id = id;
    _pinned = true;
    notifyListeners();
    return false;
  }

  void clear() {
    if (_id == null) return;
    _id = null;
    _pinned = false;
    notifyListeners();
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
  });

  /// Widget keys for the compact stats and full status blocks inside an expanded card with both.
  static const expandedStatsKey = ValueKey('project-expanded-stats');
  static const expandedStatusKey = ValueKey('project-expanded-status');

  final ProjectInfo project;
  final ProjectDensity density;
  final DateTime now;

  /// Maximum collapsed status lines for idle cards; defaults to [defaultStatusMaxLines].
  final int? statusMaxLines;

  /// Optional shared accordion coordinator; when null, the card manages its own expansion state.
  final ProjectCardExpansion? expansion;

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
    final hasBody = p.hasStats || p.status.isNotEmpty;
    final bodyGap = density == ProjectDensity.full ? 4.0 : 2.0;
    return box + row1 + (hasBody ? bodyGap + statusBlock : 0);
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
    if (Scrollable.maybeOf(context) != null) {
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    }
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

    Widget buildHeader(Widget titleWidget) => Row(
          children: [
            projectIcon,
            const SizedBox(width: 8),
            Expanded(child: titleWidget),
            const SizedBox(width: 8),
            if (statusWidget != null) ...[statusWidget, const SizedBox(width: 5)],
            Text(whenText, maxLines: 1, style: small?.copyWith(color: statusColor)),
          ],
        );

    if (active != null) {
      final header = buildHeader(Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle));
      final latest = active.question != null ? l.workerAsks(active.question!) : active.latest ?? l.workerStarting;
      final meta = active.model ?? '';
      final children = switch (density) {
        ProjectDensity.full => [
            header,
            const SizedBox(height: 4),
            if (active.computer)
              Row(
                children: [
                  const Icon(Icons.desktop_mac_outlined, size: ProjectCard._detailIcon, color: kPresenceWorkerAccent),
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
                  const Icon(Icons.memory, size: ProjectCard._detailIcon, color: Colors.white38),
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
      return Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(horizontal: hPad, vertical: density.padding),
        decoration: sideCardDecoration(active: true),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      );
    }

    // Idle project card: permanently shows up to 2 lines of stats when present, else up to 2 lines
    // of status; expanding via hover/tap reveals full status (with compact stats above it when both exist).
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

    Widget buildExpandedBody() {
      if (hasStats && hasDistinctStatus) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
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
          ],
        );
      }
      return ProjectStatusText(collapsedText, style: statusStyle);
    }

    return LayoutBuilder(
      builder: (context, box) {
        final contentWidth = math.max(0.0, box.maxWidth - 2 - 2 * hPad);
        final canExpand = collapsedText.isNotEmpty &&
            ((hasStats && hasDistinctStatus) ||
                ProjectStatusMarkup.exceedsMaxLines(
                  collapsedText,
                  style: resolvedStatus,
                  maxLines: collapsedLimit,
                  maxWidth: contentWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ));
        final expanded = canExpand && _wantsExpanded;

        final header = buildHeader(Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle));
        final children = [
          header,
          if (collapsedText.isNotEmpty) ...[
            SizedBox(height: density == ProjectDensity.full ? 4 : 2),
            AnimatedSize(
              duration: _expandDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topLeft,
              onEnd: () {
                if (expanded) _ensureVisible();
              },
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
          ],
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
