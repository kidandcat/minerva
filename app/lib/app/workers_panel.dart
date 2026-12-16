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

/// A compact card for a temporary ad-hoc worker in [AdHocWorkersStrip].
class AdHocWorkerCard extends StatelessWidget {
  const AdHocWorkerCard({super.key, required this.worker, required this.density, required this.now});

  final WorkerInfo worker;
  final AdHocWorkerDensity density;
  final DateTime now;

  static const _titleSize = 14.0, _titleHeight = 1.25;
  static const _smallSize = 12.0, _smallHeight = 1.3;
  static const _icon = 14.0, _detailIcon = 12.0;

  static String? _metaText(WorkerInfo w) {
    final parts = [
      if (w.model != null && w.model!.isNotEmpty) w.model!,
      if (w.project != null && w.project!.isNotEmpty) w.project!,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// Maximum vertical pixels [w]'s card takes up at [density].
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
  Widget build(BuildContext context) {
    final w = worker;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final small = t.bodySmall?.copyWith(fontSize: _smallSize, height: _smallHeight);
    final titleStyle = t.labelLarge?.copyWith(color: Colors.white, fontSize: _titleSize, height: _titleHeight);
    final (_, color) = workerStatusLook(l, w.status);
    final latest = w.running && w.question != null
        ? l.workerAsks(w.question!)
        : w.latest ?? (w.running ? l.workerStarting : null);
    final meta = _metaText(w);
    final took = workerDuration(w.elapsed(now));

    final header = Row(
      children: [
        WorkerStatusIcon(status: w.status, color: color),
        const SizedBox(width: 8),
        if (w.computer) ...[
          Icon(Icons.desktop_mac_outlined, size: _detailIcon, color: color),
          const SizedBox(width: 5),
        ] else if (w.phoneCall) ...[
          Icon(Icons.phone_in_talk_outlined, size: _detailIcon, color: color),
          const SizedBox(width: 5),
        ],
        Expanded(child: Text(w.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: titleStyle)),
        const SizedBox(width: 8),
        Text(took, maxLines: 1, style: small?.copyWith(color: color)),
      ],
    );

    final compactLine = latest ?? meta;

    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(
        horizontal: density == AdHocWorkerDensity.detailed ? 12 : 10,
        vertical: density.padding,
      ),
      decoration: sideCardDecoration(active: w.running),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: switch (density) {
          AdHocWorkerDensity.detailed => [
              header,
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
                      size: _detailIcon,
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
              header,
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
          AdHocWorkerDensity.line => [header],
        },
      ),
    );
  }
}
