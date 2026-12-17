import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../workers/workers.dart';

/// How wide a column of cards at the side of the orb is.
double sidePanelWidth(BuildContext context) => (MediaQuery.sizeOf(context).width * 0.3).clamp(220.0, 340.0);

/// A side or top card's box: dark, rounded, its border lit while [active] or [highlighted].
BoxDecoration sideCardDecoration({bool active = false, bool highlighted = false}) => BoxDecoration(
      color: const Color(0xFF141019),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(
        color: active
            ? kPresenceWorkerAccent.withValues(alpha: 0.35)
            : (highlighted ? Colors.white24 : Colors.white10),
      ),
    );

/// A worker's status as the cards show it: its name and color.
(String, Color) workerStatusLook(AppLocalizations l, String status) => switch (status) {
      'running' => (l.workerRunning, kPresenceWorkerAccent),
      'done' => (l.workerDone, const Color(0xFF4ADE80)),
      'failed' => (l.workerFailed, const Color(0xFFFF5C5C)),
      'interrupted' => (l.workerInterrupted, Colors.white54),
      _ => (l.workerStopped, Colors.white54),
    };

/// "45 s", "4 min 12 s", "1 h 05 min".
String workerDuration(Duration d) {
  if (d.isNegative) d = Duration.zero;
  if (d.inHours > 0) return '${d.inHours} h ${(d.inMinutes % 60).toString().padLeft(2, '0')} min';
  if (d.inMinutes > 0) return '${d.inMinutes} min ${d.inSeconds % 60} s';
  return '${d.inSeconds} s';
}

/// Fades [child] in over the previous progress note when a new one comes.
Widget fadingWorkerNote(String? keyText, Widget child) => AnimatedSwitcher(
      duration: const Duration(milliseconds: 400),
      layoutBuilder: (current, previous) => Stack(alignment: Alignment.topLeft, children: [...previous, ?current]),
      child: child,
    );

/// Whether plain [text] overflows [maxLines] within [maxWidth] at [style] and [textScaler].
bool textExceedsMaxLines(
  String text, {
  required TextStyle? style,
  required int maxLines,
  required double maxWidth,
  required TextDirection textDirection,
  required TextScaler textScaler,
}) {
  if (text.isEmpty || !maxWidth.isFinite || maxWidth <= 0) return false;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: maxLines,
    textDirection: textDirection,
    textScaler: textScaler,
  )..layout(maxWidth: maxWidth);
  final exceeded = painter.didExceedMaxLines;
  painter.dispose();
  return exceeded;
}

/// Measures single-line width of [text] at [style] and [textScaler].
double measureSingleLineWidth(
  String text, {
  required TextStyle? style,
  required TextDirection textDirection,
  required TextScaler textScaler,
}) {
  if (text.isEmpty) return 0;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: textDirection,
    textScaler: textScaler,
  )..layout();
  final w = painter.width;
  painter.dispose();
  return w;
}

/// Ensures an expanded card is scrolled into view inside its enclosing [Scrollable], keeping the
/// card's header visible at the top when the expanded card is taller than the viewport.
void scrollCardIntoView(BuildContext context) {
  final scrollable = Scrollable.maybeOf(context);
  if (scrollable == null) return;
  final box = context.findRenderObject() as RenderBox?;
  final viewportH = scrollable.position.viewportDimension;
  final policy = box != null && box.size.height > viewportH
      ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
      : ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
  Scrollable.ensureVisible(
    context,
    duration: const Duration(milliseconds: 140),
    curve: Curves.easeOutCubic,
    alignmentPolicy: policy,
  );
}

/// Coordinates accordion-style expansion across a group of project and worker cards so at most
/// one card is expanded (via hover or tap/click) at any time.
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

/// A worker's status as an icon: a spinner while it runs.
class WorkerStatusIcon extends StatelessWidget {
  const WorkerStatusIcon({super.key, required this.status, required this.color});

  final String status;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: 14,
        child: switch (status) {
          'running' => CircularProgressIndicator(strokeWidth: 2, color: color),
          'done' => Icon(Icons.check_circle, size: 14, color: color),
          'failed' => Icon(Icons.error_outline, size: 14, color: color),
          _ => Icon(Icons.stop_circle_outlined, size: 14, color: color),
        },
      );
}

/// A line of a card's details (model, project), with its icon.
class CardDetail extends StatelessWidget {
  const CardDetail({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Row(
          children: [
            Icon(icon, size: AdHocWorkerCard._detailIcon, color: Colors.white38),
            const SizedBox(width: 6),
            Expanded(
              child: Text(text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Colors.white38, fontSize: AdHocWorkerCard._smallSize, height: AdHocWorkerCard._smallHeight)),
            ),
          ],
        ),
      );
}

/// How much a temporary ad-hoc worker card at the top shows, from most to least.
enum AdHocWorkerDensity {
  /// Title + duration, 1-line progress/outcome note, and model/folder detail (~74 px).
  detailed(8),

  /// Title + duration and 1-line progress/outcome/model (~50 px).
  compact(6),

  /// Title + duration only (~30 px).
  line(5);

  const AdHocWorkerDensity(this.padding);

  /// A card's top and bottom padding.
  final double padding;
}

typedef AdHocStripLayout = ({
  AdHocWorkerDensity density,
  int count,
  int overflow,
  double cardWidth,
  double moreWidth,
});

/// Temporary top strip above the orb for ad-hoc workers (computer use, loose tasks, or folders
/// outside the projects directory). Fades in when one runs or finished recently and disappears
/// once none remain.
class AdHocWorkersStrip extends StatelessWidget {
  const AdHocWorkersStrip({
    super.key,
    required this.workers,
    required this.now,
    this.padding = const EdgeInsets.fromLTRB(8, 12, 8, 6),
  });

  final List<WorkerInfo> workers;
  final DateTime now;
  final EdgeInsets padding;

  static const _minCardWidth = 200.0;
  static const _maxCardWidth = 380.0;
  static const _gap = 8.0;

  static double _moreWidth(TextScaler scaler) => (scaler.scale(76.0) + 12).ceilToDouble();

  /// Computes how many [workers] fit horizontally and at what [AdHocWorkerDensity] vertically inside
  /// [size].
  static AdHocStripLayout layout(List<WorkerInfo> workers, Size size, TextScaler scaler) {
    if (workers.isEmpty || size.width < 160 || size.height <= 0) {
      return (density: AdHocWorkerDensity.line, count: 0, overflow: 0, cardWidth: 0, moreWidth: 0);
    }

    final mw = _moreWidth(scaler);
    late int count;
    late int overflow;
    late double cardWidth;

    if (workers.length == 1) {
      count = 1;
      overflow = 0;
      cardWidth = math.min(size.width, _maxCardWidth);
    } else {
      final slots = ((size.width + _gap) / (_minCardWidth + _gap)).floor().clamp(1, 3);
      if (workers.length <= slots) {
        count = workers.length;
        overflow = 0;
        cardWidth = math.min(_maxCardWidth, (size.width - (count - 1) * _gap) / count);
      } else if (size.width >= 120.0 + _gap + mw) {
        final slotsWithMore = ((size.width - mw) / (_minCardWidth + _gap)).floor().clamp(1, 3);
        count = math.min(workers.length, slotsWithMore);
        overflow = workers.length - count;
        cardWidth = math.min(_maxCardWidth, (size.width - mw - count * _gap) / count);
      } else {
        count = 1;
        overflow = 0;
        cardWidth = size.width;
      }
    }

    final visible = workers.take(count).toList();
    AdHocWorkerDensity? picked;
    for (final d in AdHocWorkerDensity.values) {
      final fits = visible.every((w) => AdHocWorkerCard.extent(w, d, scaler) <= size.height);
      if (fits) {
        picked = d;
        break;
      }
    }
    if (picked == null) {
      return (density: AdHocWorkerDensity.line, count: 0, overflow: 0, cardWidth: 0, moreWidth: 0);
    }

    return (
      density: picked,
      count: count,
      overflow: overflow,
      cardWidth: cardWidth,
      moreWidth: overflow > 0 ? mw : 0,
    );
  }

  @override
  Widget build(BuildContext context) {
    final content = workers.isEmpty
        ? const SizedBox.shrink(key: ValueKey('empty'))
        : Padding(
            key: const ValueKey('strip'),
            padding: padding,
            child: LayoutBuilder(
              builder: (context, box) {
                final scaler = MediaQuery.textScalerOf(context);
                final plan = AdHocWorkersStrip.layout(workers, box.biggest, scaler);
                if (plan.count == 0) return const SizedBox.shrink();
                final l = AppLocalizations.of(context);
                final t = Theme.of(context).textTheme;
                return ClipRect(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final (i, w) in workers.take(plan.count).indexed) ...[
                          if (i > 0) const SizedBox(width: _gap),
                          SizedBox(
                            width: plan.cardWidth,
                            child: AdHocWorkerCard(
                              key: ValueKey(w.id),
                              worker: w,
                              density: plan.density,
                              now: now,
                            ),
                          ),
                        ],
                        if (plan.overflow > 0) ...[
                          const SizedBox(width: _gap),
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: plan.moreWidth),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              decoration: sideCardDecoration(),
                              child: Text(
                                l.workersMore(plan.overflow),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.bodySmall?.copyWith(
                                  color: Colors.white54,
                                  fontSize: AdHocWorkerCard._smallSize,
                                  height: AdHocWorkerCard._smallHeight,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          );

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 300),
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.topCenter,
        children: [...previous, ?current],
      ),
      child: content,
    );
  }
}

/// A compact card for a temporary ad-hoc worker in [AdHocWorkersStrip] or [RemoteProjectsPage].
///
/// When [expandable] is enabled (or [expansion] is provided), tapping or hovering expands the card
/// to show the full title, full progress note or multi-line report, and full metadata without
/// line limits while keeping the collapsed state compact.
class AdHocWorkerCard extends StatefulWidget {
  const AdHocWorkerCard({
    super.key,
    required this.worker,
    required this.density,
    required this.now,
    this.expansion,
    this.expandable,
  });

  /// Widget key for the full untruncated progress/report text inside an expanded worker card.
  static const expandedBodyKey = ValueKey('worker-expanded-body');

  final WorkerInfo worker;
  final AdHocWorkerDensity density;
  final DateTime now;

  /// Optional shared accordion coordinator; enables tap/hover expansion when set.
  final ProjectCardExpansion? expansion;

  /// Whether tapping/hovering expands truncated content. Defaults to true when [expansion] is set,
  /// else false (keeping [AdHocWorkersStrip] strictly fixed-height).
  final bool? expandable;

  bool get isExpandable => expandable ?? (expansion != null);

  static const _titleSize = 14.0, _titleHeight = 1.25;
  static const _smallSize = 12.0, _smallHeight = 1.3, _noteHeight = 1.35;
  static const _icon = 14.0, _detailIcon = 12.0;

  static String? _metaText(WorkerInfo w) {
    final parts = [
      if (w.model != null && w.model!.isNotEmpty) w.model!,
      if (w.project != null && w.project!.isNotEmpty) w.project!,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// Maximum vertical pixels [w]'s collapsed card takes up at [density].
  static double extent(WorkerInfo w, AdHocWorkerDensity density, TextScaler scaler) {
    final title = (scaler.scale(_titleSize) * _titleHeight).ceilToDouble();
    final small = (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();
    final box = 2 + 2 * density.padding;
    final row1 = math.max(title, math.max(_icon, small));
    final hasLatest = w.running || (w.latest != null);
    final hasMeta = _metaText(w) != null;
    return box +
        switch (density) {
          AdHocWorkerDensity.detailed => row1 +
              (hasLatest ? 3 + small : 0) +
              (hasMeta ? 3 + math.max(_detailIcon, small) : 0),
          AdHocWorkerDensity.compact => row1 + (hasLatest || hasMeta ? 2 + small : 0),
          AdHocWorkerDensity.line => row1,
        };
  }

  @override
  State<AdHocWorkerCard> createState() => _AdHocWorkerCardState();
}

class _AdHocWorkerCardState extends State<AdHocWorkerCard> {
  static const _expandDuration = Duration(milliseconds: 180);

  ProjectCardExpansion? _localExpansion;
  bool _hovered = false;
  bool _hoverSuppressed = false;
  bool _wasExpanded = false;

  ProjectCardExpansion? get _activeExpansion {
    if (!widget.isExpandable) return null;
    return widget.expansion ?? (_localExpansion ??= ProjectCardExpansion());
  }

  String get _cardId => 'w:${widget.worker.id}';

  bool get _wantsExpanded => _activeExpansion?.isExpanded(_cardId) ?? false;

  @override
  void initState() {
    super.initState();
    _activeExpansion?.addListener(_onExpansionChanged);
    _wasExpanded = _wantsExpanded;
  }

  @override
  void didUpdateWidget(AdHocWorkerCard old) {
    super.didUpdateWidget(old);
    if (old.expansion != widget.expansion || old.expandable != widget.expandable) {
      final prev = old.expansion ?? _localExpansion;
      prev?.removeListener(_onExpansionChanged);
      if (widget.expansion != null || !widget.isExpandable) {
        _localExpansion?.dispose();
        _localExpansion = null;
      }
      _activeExpansion?.addListener(_onExpansionChanged);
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
      _activeExpansion?.hoverEnter(_cardId);
    }
  }

  void _onExit(PointerEvent _) {
    _hovered = false;
    _hoverSuppressed = false;
    _activeExpansion?.hoverExit(_cardId);
  }

  void _onTap() {
    final expansion = _activeExpansion;
    if (expansion == null) return;
    final collapsed = expansion.toggleTap(_cardId);
    _hoverSuppressed = collapsed && _hovered;
  }

  void _ensureVisible() {
    if (!mounted) return;
    scrollCardIntoView(context);
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.worker;
    final density = widget.density;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final defaultText = DefaultTextStyle.of(context).style;
    final small = t.bodySmall?.copyWith(fontSize: AdHocWorkerCard._smallSize, height: AdHocWorkerCard._smallHeight);
    final expandedNote = small?.copyWith(
      height: AdHocWorkerCard._noteHeight,
      color: Colors.white.withValues(alpha: 0.85),
    );
    final titleStyle =
        t.labelLarge?.copyWith(color: Colors.white, fontSize: AdHocWorkerCard._titleSize, height: AdHocWorkerCard._titleHeight);
    final (_, color) = workerStatusLook(l, w.status);
    final latest = w.running && w.question != null
        ? l.workerAsks(w.question!)
        : w.latest ?? (w.running ? l.workerStarting : null);
    final fullResult = !w.running && w.result != null && w.result!.trim().isNotEmpty ? w.result!.trim() : null;
    final expandedBody = w.running && w.question != null ? l.workerAsks(w.question!) : (fullResult ?? latest);
    final meta = AdHocWorkerCard._metaText(w);
    final took = workerDuration(w.elapsed(widget.now));
    final hPad = density == AdHocWorkerDensity.detailed ? 12.0 : 10.0;

    Widget buildHeader({required bool expanded}) => Row(
          crossAxisAlignment: expanded ? CrossAxisAlignment.start : CrossAxisAlignment.center,
          children: [
            Padding(
              padding: EdgeInsets.only(top: expanded ? 2 : 0),
              child: WorkerStatusIcon(status: w.status, color: color),
            ),
            const SizedBox(width: 8),
            if (w.computer) ...[
              Padding(
                padding: EdgeInsets.only(top: expanded ? 3 : 0),
                child: Icon(Icons.desktop_mac_outlined, size: AdHocWorkerCard._detailIcon, color: color),
              ),
              const SizedBox(width: 5),
            ] else if (w.phoneCall) ...[
              Padding(
                padding: EdgeInsets.only(top: expanded ? 3 : 0),
                child: Icon(Icons.phone_in_talk_outlined, size: AdHocWorkerCard._detailIcon, color: color),
              ),
              const SizedBox(width: 5),
            ],
            Expanded(
              child: Text(
                w.title,
                maxLines: expanded ? null : 1,
                overflow: expanded ? null : TextOverflow.ellipsis,
                style: titleStyle,
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: EdgeInsets.only(top: expanded ? 1 : 0),
              child: Text(took, maxLines: 1, style: small?.copyWith(color: color)),
            ),
          ],
        );

    final compactLine = latest ?? meta;

    List<Widget> buildCollapsedChildren() => switch (density) {
          AdHocWorkerDensity.detailed => [
              buildHeader(expanded: false),
              if (latest != null) ...[
                const SizedBox(height: 3),
                fadingWorkerNote(
                  latest,
                  Text(
                    latest,
                    key: ValueKey(latest),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small?.copyWith(color: Colors.white70),
                  ),
                ),
              ],
              if (meta != null) ...[
                const SizedBox(height: 3),
                Row(
                  children: [
                    Icon(
                      w.computer && (w.model == null || w.model!.isEmpty) ? Icons.folder_outlined : Icons.memory,
                      size: AdHocWorkerCard._detailIcon,
                      color: Colors.white38,
                    ),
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
          AdHocWorkerDensity.compact => [
              buildHeader(expanded: false),
              if (compactLine != null) ...[
                const SizedBox(height: 2),
                fadingWorkerNote(
                  compactLine,
                  Text(
                    compactLine,
                    key: ValueKey(compactLine),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small?.copyWith(color: Colors.white60),
                  ),
                ),
              ],
            ],
          AdHocWorkerDensity.line => [buildHeader(expanded: false)],
        };

    if (!widget.isExpandable) {
      return Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(horizontal: hPad, vertical: density.padding),
        decoration: sideCardDecoration(active: w.running),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: buildCollapsedChildren(),
        ),
      );
    }

    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final resolvedTitle = defaultText.merge(titleStyle);
    final resolvedSmall = defaultText.merge(small);
    final tookWidth = measureSingleLineWidth(
      took,
      style: resolvedSmall,
      textDirection: textDirection,
      textScaler: textScaler,
    );
    final badgeWidth = (w.computer || w.phoneCall) ? (AdHocWorkerCard._detailIcon + 5.0) : 0.0;

    return LayoutBuilder(
      builder: (context, box) {
        final contentWidth = math.max(0.0, box.maxWidth - 2 - 2 * hPad);
        final titleWidth = math.max(0.0, contentWidth - AdHocWorkerCard._icon - 8 - badgeWidth - 8 - tookWidth);
        final metaWidth = math.max(0.0, contentWidth - AdHocWorkerCard._detailIcon - 6);

        final titleOverflows = textExceedsMaxLines(
          w.title,
          style: resolvedTitle,
          maxLines: 1,
          maxWidth: titleWidth,
          textDirection: textDirection,
          textScaler: textScaler,
        );
        final bodyHasMore = expandedBody != null &&
            (expandedBody != latest ||
                density == AdHocWorkerDensity.line ||
                textExceedsMaxLines(
                  expandedBody,
                  style: resolvedSmall,
                  maxLines: 1,
                  maxWidth: contentWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ));
        final metaHasMore = meta != null &&
            (density == AdHocWorkerDensity.line ||
                (density == AdHocWorkerDensity.compact && latest != null) ||
                textExceedsMaxLines(
                  meta,
                  style: resolvedSmall,
                  maxLines: 1,
                  maxWidth: metaWidth,
                  textDirection: textDirection,
                  textScaler: textScaler,
                ));
        final canExpand = titleOverflows || bodyHasMore || metaHasMore;
        final expanded = canExpand && _wantsExpanded;

        final children = expanded
            ? <Widget>[
                buildHeader(expanded: true),
                if (expandedBody != null) ...[
                  const SizedBox(height: 4),
                  w.running
                      ? fadingWorkerNote(
                          expandedBody,
                          Text(
                            expandedBody,
                            key: AdHocWorkerCard.expandedBodyKey,
                            style: expandedNote,
                          ),
                        )
                      : Text(
                          expandedBody,
                          key: AdHocWorkerCard.expandedBodyKey,
                          style: expandedNote,
                        ),
                ],
                if (meta != null) ...[
                  const SizedBox(height: 5),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Icon(
                          w.computer && (w.model == null || w.model!.isEmpty) ? Icons.folder_outlined : Icons.memory,
                          size: AdHocWorkerCard._detailIcon,
                          color: Colors.white38,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          meta,
                          style: small?.copyWith(color: Colors.white38),
                        ),
                      ),
                    ],
                  ),
                ],
              ]
            : buildCollapsedChildren();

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
              decoration: sideCardDecoration(active: w.running, highlighted: expanded),
              child: AnimatedSize(
                duration: _expandDuration,
                curve: Curves.easeOutCubic,
                alignment: Alignment.topLeft,
                onEnd: () {
                  if (expanded) _ensureVisible();
                },
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: children,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
