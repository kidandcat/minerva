import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../workers/workers.dart';
import 'main_view.dart';

/// The background workers, cards floating in a column at the right of the orb: the running ones,
/// then the ones that finished lately ([Workers.board]). Each card has the worker's title, status, how
/// long it has run, its latest progress note (faded in as a new one comes) and its project. Never
/// scrolled: the cards get denser until they all fit ([WorkerDensity]), and only past that are the
/// oldest left out, counted in a "+N" line; nothing while there are none.
class WorkersPanel extends StatefulWidget {
  const WorkersPanel({super.key, required this.workers});

  final Workers workers;

  /// The roomiest density at which all of [workers] fit in [height], and how many show at it:
  /// all, unless even one-line rows don't fit (then as many whole cards as fit with the "+N" line
  /// under them, at least one).
  static (WorkerDensity, int) layout(List<WorkerInfo> workers, double height, TextScaler scaler) {
    int fitting(WorkerDensity d, double room) {
      var used = 0.0;
      var n = 0;
      for (final w in workers) {
        final next = used + (n == 0 ? 0 : d.gap) + WorkerCard.extent(w, WorkerCard.densityOf(w, d), scaler);
        if (next > room) break;
        used = next;
        n++;
      }
      return n;
    }

    var d = WorkerDensity.full;
    while (d != WorkerDensity.line && fitting(d, height) < workers.length) {
      d = WorkerDensity.values[d.index + 1];
    }
    if (fitting(d, height) >= workers.length) return (d, workers.length);
    return (d, math.max(1, fitting(d, height - d.gap - WorkerCard.moreExtent(scaler))));
  }

  @override
  State<WorkersPanel> createState() => _WorkersPanelState();
}

/// How much a worker card says, from the most to the least.
enum WorkerDensity {
  /// Its title (2 lines), status and how long it has run, latest note (2 lines), model and
  /// project. About 160 px.
  full(10, 8),

  /// Its title with the status icon and time on the right, and one line under it: its project
  /// and latest note. About 50 px.
  snug(6, 6),

  /// Just the title with the status icon and time on the right. About 30 px. A running worker's
  /// card never goes below [snug], so what it is at stays readable.
  line(5, 4);

  const WorkerDensity(this.padding, this.gap);

  /// A card's top and bottom padding.
  final double padding;

  /// The room between two cards.
  final double gap;
}

class _WorkersPanelState extends State<WorkersPanel> {
  /// The most workers asked for; fewer show when not even their one-line rows fit.
  static const _most = 30;

  /// Ticks the running times, and lets finished workers go once they are no longer recent.
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    widget.workers.addListener(_changed);
  }

  @override
  void didUpdateWidget(WorkersPanel old) {
    super.didUpdateWidget(old);
    if (old.workers != widget.workers) {
      old.workers.removeListener(_changed);
      widget.workers.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.workers.removeListener(_changed);
    _tick?.cancel();
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final shown = widget.workers.board(limit: _most);
    if (shown.isEmpty) {
      _tick?.cancel();
      _tick = null;
      return const SizedBox.shrink();
    }
    _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final now = DateTime.now();
    return SizedBox(
      width: sidePanelWidth(context),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 14, 14, 12),
        child: LayoutBuilder(
          builder: (context, box) {
            final (density, count) = WorkersPanel.layout(shown, box.maxHeight, MediaQuery.textScalerOf(context));
            final more = shown.length - count;
            return ClipRect(
              child: SingleChildScrollView(
                // Never scrolled: only so a card taller than counted is cut off, not overflowing.
                physics: const NeverScrollableScrollPhysics(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final (i, w) in shown.take(count).indexed) ...[
                      if (i > 0) SizedBox(height: density.gap),
                      WorkerCard(key: ValueKey(w.id), worker: w, density: WorkerCard.densityOf(w, density), now: now),
                    ],
                    if (more > 0) ...[
                      SizedBox(height: density.gap),
                      Center(
                        child: Text(l.workersMore(more),
                            style: t.bodySmall?.copyWith(
                                color: Colors.white38,
                                fontSize: WorkerCard._smallSize,
                                height: WorkerCard._smallHeight)),
                      ),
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

/// How wide a column of cards at the side of the orb is (the workers', the projects').
double sidePanelWidth(BuildContext context) => (MediaQuery.sizeOf(context).width * 0.3).clamp(220.0, 340.0);

/// A side card's box: dark, rounded, its border lit while [active].
BoxDecoration sideCardDecoration({bool active = false}) => BoxDecoration(
      color: const Color(0xFF141019),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: active ? kPresenceWorkerAccent.withValues(alpha: 0.35) : Colors.white10),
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

/// A worker's card in the [WorkersPanel], at a [WorkerDensity].
class WorkerCard extends StatelessWidget {
  const WorkerCard({super.key, required this.worker, required this.density, required this.now});

  final WorkerInfo worker;
  final WorkerDensity density;
  final DateTime now;

  // The text sizes and line heights, fixed so a card's height can be told before it is laid out.
  static const _titleSize = 14.0, _titleHeight = 1.25;
  static const _smallSize = 12.0, _smallHeight = 1.3, _noteHeight = 1.35;
  static const _icon = 14.0, _detailIcon = 12.0;

  /// The density [w]'s card shows at in a panel at [density]: a running worker's never below
  /// [WorkerDensity.snug].
  static WorkerDensity densityOf(WorkerInfo w, WorkerDensity density) =>
      density == WorkerDensity.line && w.running ? WorkerDensity.snug : density;

  /// The most [w]'s card can take up at [density] (a title or note that may wrap counted as two
  /// lines).
  static double extent(WorkerInfo w, WorkerDensity density, TextScaler scaler) {
    // A paragraph's height is rounded up to a whole pixel.
    final title = (scaler.scale(_titleSize) * _titleHeight).ceilToDouble();
    final titles = (scaler.scale(_titleSize) * _titleHeight * 2).ceilToDouble();
    final small = (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();
    final notes = (scaler.scale(_smallSize) * _noteHeight * 2).ceilToDouble();
    final detail = 2 + math.max(_detailIcon, small);
    // The border's pixel above and below, and the padding.
    final box = 2 + 2 * density.padding;
    return box +
        switch (density) {
          WorkerDensity.full => math.max(2 + _icon, titles) +
              4 +
              small +
              (w.latest != null || w.running ? 6 + notes : 0) +
              (w.model != null || w.project != null ? 8 : 0) +
              (w.model != null ? detail : 0) +
              (w.project != null ? detail : 0),
          WorkerDensity.snug => math.max(title, math.max(_icon, small)) + (_hasSecond(w) ? 2 + small : 0),
          WorkerDensity.line => math.max(title, math.max(_icon, small)),
        };
  }

  /// The "+N" line's height under the cards that fit.
  static double moreExtent(TextScaler scaler) => (scaler.scale(_smallSize) * _smallHeight).ceilToDouble();

  /// Whether a [WorkerDensity.snug] card has a line under the title.
  static bool _hasSecond(WorkerInfo w) => w.project != null || w.latest != null || w.running;

  @override
  Widget build(BuildContext context) {
    final w = worker;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final small = t.bodySmall?.copyWith(fontSize: _smallSize, height: _smallHeight);
    final note = small?.copyWith(height: _noteHeight);
    final (status, color) = workerStatusLook(l, w.status);
    final latest = w.latest ?? (w.running ? l.workerStarting : null);
    final took = workerDuration(w.elapsed(now));
    final title = t.labelLarge?.copyWith(color: Colors.white, fontSize: _titleSize, height: _titleHeight);
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: density == WorkerDensity.full ? 12 : 10, vertical: density.padding),
      decoration: sideCardDecoration(active: w.running),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: switch (density) {
          WorkerDensity.full => [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                      padding: const EdgeInsets.only(top: 2), child: WorkerStatusIcon(status: w.status, color: color)),
                  const SizedBox(width: 8),
                  Expanded(child: Text(w.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: title)),
                ],
              ),
              const SizedBox(height: 4),
              Text('$status · $took',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: color)),
              if (latest != null) ...[
                const SizedBox(height: 6),
                _fading(latest,
                    Text(latest,
                        key: ValueKey(latest),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: note?.copyWith(color: Colors.white70))),
              ],
              if (w.model != null || w.project != null) ...[
                const SizedBox(height: 8),
                if (w.model != null) CardDetail(icon: Icons.memory, text: w.model!),
                if (w.project != null) CardDetail(icon: Icons.folder_outlined, text: w.project!),
              ],
            ],
          WorkerDensity.snug || WorkerDensity.line => [
              Row(
                children: [
                  WorkerStatusIcon(status: w.status, color: color),
                  const SizedBox(width: 8),
                  Expanded(child: Text(w.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: title)),
                  const SizedBox(width: 8),
                  Text(took, maxLines: 1, style: small?.copyWith(color: color)),
                ],
              ),
              if (density == WorkerDensity.snug && _hasSecond(w)) ...[
                const SizedBox(height: 2),
                _fading(
                    latest,
                    Text.rich(
                      TextSpan(children: [
                        if (w.project != null)
                          TextSpan(text: w.project, style: TextStyle(color: kAccent.withValues(alpha: 0.8))),
                        if (w.project != null && latest != null) const TextSpan(text: ' · '),
                        if (latest != null) TextSpan(text: latest),
                      ]),
                      key: ValueKey(latest),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small?.copyWith(color: Colors.white60),
                    )),
              ],
            ],
        },
      ),
    );
  }

  /// [child] (the latest note), faded in over the one before when a new note comes.
  static Widget _fading(String? latest, Widget child) => AnimatedSwitcher(
        duration: const Duration(milliseconds: 400),
        layoutBuilder: (current, previous) => Stack(alignment: Alignment.topLeft, children: [...previous, ?current]),
        child: child,
      );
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
            Icon(icon, size: WorkerCard._detailIcon, color: Colors.white38),
            const SizedBox(width: 6),
            Expanded(
              child: Text(text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Colors.white38, fontSize: WorkerCard._smallSize, height: WorkerCard._smallHeight)),
            ),
          ],
        ),
      );
}
