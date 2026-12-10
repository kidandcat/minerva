import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../brain/models.dart';
import '../l10n/l10n.dart';
import 'usage.dart';

/// The usage limits of the providers Minerva runs on, at the start of the status bar: one dial
/// per provider, its logo in the middle and two rings around it, the plan's five hours outside
/// and its week inside (see [hasRing]), each full with the whole limit left and emptying as it is
/// spent. Their color is where the spending is heading by the reset, not what is left: green,
/// yellow as the projection nears 100 %, orange up to 105 % and red past it (see [paceColor] and
/// [dialRings]). Hovering a dial (tapping it on a touch screen) enlarges it and opens a card with
/// each limit's percent left, reset and projection, a model's own limits too. Nothing when no
/// provider could be read.
class UsageRings extends StatelessWidget {
  const UsageRings({super.key, required this.monitor, this.dialSize = 40});

  /// The desktop's [UsageMonitor], or on the phone what the desktop sent.
  final UsageSource monitor;
  final double dialSize;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: monitor,
        builder: (context, _) {
          final shown = monitor.shown;
          if (shown.isEmpty) return const SizedBox.shrink();
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (i, u) in shown.indexed) ...[
                if (i > 0) SizedBox(width: dialSize / 4),
                UsageDial(usage: u, size: dialSize),
              ],
            ],
          );
        },
      );
}

/// A limit's color (its ring, its percent left, its outlook line) for the percent it is projected
/// to reach by the reset ([UsageProjection.percent]), in clear steps: green up to 70 %, turning
/// yellow by 85 % and yellow up to 100 % (it lasts, if only just), orange from 100 % to 105 % (it
/// runs out right at the reset), and plain red past 105 % (it runs out before the reset, or already
/// has). Spending less than the limit is never a problem: it is never orange or red.
Color paceColor(double projected) {
  if (projected > 105) return paceRed;
  if (projected >= 100) return paceOrange;
  if (projected >= 85) return paceYellow;
  if (projected > 70) return Color.lerp(paceGreen, paceYellow, (projected - 70) / 15)!;
  return paceGreen;
}

/// [paceColor]'s steps.
const paceGreen = Color(0xFF4ADE80), paceYellow = Color(0xFFFACC15), paceOrange = Color(0xFFFF8A00);
const paceRed = Color(0xFFFF2E2E);

/// The rings from the outside in: the plan's own limits first (shortest window outermost), then
/// the ones of a model or model group.
List<UsageWindow> ringOrder(List<UsageWindow> windows) => [...windows]..sort((a, b) {
    final s = (a.scope == null ? 0 : 1).compareTo(b.scope == null ? 0 : 1);
    if (s != 0) return s;
    final k = a.kind.index.compareTo(b.kind.index);
    return k != 0 ? k : (a.minutes ?? 0).compareTo(b.minutes ?? 0);
  });

/// Whether a limit gets a ring in the dial: only the plan's own five hours and week. The others
/// (a model's or model group's week, a window of another length) are only in the card.
bool hasRing(UsageWindow w) => w.scope == null && w.kind != UsageKind.other;

/// The dial's rings, outermost first, each with the projection its color goes by: the worst of its
/// own and of the provider's limits without a ring (a model's week, a window of another length),
/// each counted on the ring closest to it in length. So the dial never looks better than the
/// provider's worst limit.
///
/// For Antigravity the dial tracks Gemini only: third-party model groups (Claude/GPT, etc., which
/// carry a non-null [UsageWindow.scope]) do not affect the dial's rings and appear only in the
/// detail card.
List<(UsageWindow, double)> dialRings(List<UsageWindow> windows, DateTime now, {BrainProvider? provider}) {
  final rings = ringOrder(windows).where(hasRing).toList();
  if (rings.isEmpty) return const [];
  final pace = [for (final w in rings) w.projectAt(now).percent];
  for (final w in windows) {
    if (hasRing(w)) continue;
    if (provider == BrainProvider.antigravity && w.scope != null) continue;
    final i = _closestRing(rings, w);
    pace[i] = math.max(pace[i], w.projectAt(now).percent);
  }
  return [for (final (i, w) in rings.indexed) (w, pace[i])];
}

/// The index of the ring in [rings] whose window is closest in length to [w]'s (the longest when
/// [w]'s is unknown).
int _closestRing(List<UsageWindow> rings, UsageWindow w) {
  final minutes = w.length?.inMinutes ?? 0;
  if (minutes <= 0) return rings.length - 1;
  double gap(UsageWindow r) => math.log(r.length!.inMinutes / minutes).abs();
  var best = 0;
  for (var i = 1; i < rings.length; i++) {
    if (gap(rings[i]) < gap(rings[best])) best = i;
  }
  return best;
}

/// One provider's dial, and its card while hovered (or, on a touch screen, from a tap on it
/// until the next tap anywhere).
class UsageDial extends StatefulWidget {
  const UsageDial({super.key, required this.usage, this.size = 40});

  final ProviderUsage usage;
  final double size;

  @override
  State<UsageDial> createState() => _UsageDialState();
}

class _UsageDialState extends State<UsageDial> with SingleTickerProviderStateMixin {
  final _card = OverlayPortalController();
  final _link = LayerLink();
  late final _hover = AnimationController(vsync: this, duration: const Duration(milliseconds: 180))
    ..addStatusListener((s) {
      if (s == AnimationStatus.dismissed && _card.isShowing) _card.hide();
    });
  late final _curve = CurvedAnimation(parent: _hover, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);

  void _enter() {
    if (!_card.isShowing) _card.show();
    _hover.forward();
  }

  void _tap() => _card.isShowing && _hover.status != AnimationStatus.reverse ? _hover.reverse() : _enter();

  /// How far left of the dial the card starts: a little, unless that would take it past the
  /// right edge of a narrow screen (the phone's), then as far as needed.
  double _cardShift(BuildContext context) {
    const shift = -6.0;
    final box = this.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return shift;
    final width = MediaQuery.sizeOf(context).width;
    final x = box.localToGlobal(Offset.zero).dx;
    return math.max(8 - x, math.min(shift, width - 8 - _UsageCard.maxWidth(width) - x));
  }

  @override
  void dispose() {
    _hover.dispose();
    _curve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final limits = ringOrder(widget.usage.windows);
    final rings = dialRings(widget.usage.windows, now, provider: widget.usage.provider);
    // On a touch screen a tap opens the card, and the next tap anywhere closes it.
    return TapRegion(
      onTapOutside: (_) => _hover.reverse(),
      child: GestureDetector(
        supportedDevices: const {PointerDeviceKind.touch},
        onTap: _tap,
        child: MouseRegion(
          onEnter: (_) => _enter(),
          onExit: (_) => _hover.reverse(),
          child: OverlayPortal(
            controller: _card,
            overlayChildBuilder: (context) => CompositedTransformFollower(
              link: _link,
              targetAnchor: Alignment.topLeft,
              followerAnchor: Alignment.bottomLeft,
              offset: Offset(_cardShift(context), -8),
              child: Align(
                alignment: Alignment.bottomLeft,
                child: IgnorePointer(
                  child: FadeTransition(
                    opacity: _curve,
                    child: ScaleTransition(
                      scale: Tween(begin: 0.85, end: 1.0).animate(_curve),
                      alignment: Alignment.bottomLeft,
                      child: _UsageCard(usage: widget.usage, limits: limits, now: DateTime.now()),
                    ),
                  ),
                ),
              ),
            ),
            child: CompositedTransformTarget(
              link: _link,
              child: ScaleTransition(
                scale: Tween(begin: 1.0, end: 1.18).animate(_curve),
                child: Semantics(
                  label: widget.usage.provider.label,
                  child: SizedBox.square(
                    dimension: widget.size,
                    child: CustomPaint(
                      painter: _RingsPainter([for (final (w, pace) in rings) (w.leftAt(now), paceColor(pace))]),
                      child: Center(
                        child: SizedBox.square(
                          dimension: _logoSize(widget.size, rings.length),
                          child: ProviderLogo(widget.usage.provider),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Ring thickness and gap for [count] rings in a dial of [size].
(double, double) _ringMetrics(double size, int count) {
  final band = size / 2 * (count > 3 ? 0.62 : 0.5);
  final step = band / math.max(count, 1);
  return (math.min(3.2, step * 0.66), math.min(1.8, step * 0.34));
}

double _logoSize(double size, int count) {
  final (stroke, gap) = _ringMetrics(size, count);
  return math.max(10, size - 2 * count * (stroke + gap) - 2 * gap);
}

/// Ring values `(leftPercent, color)` painted by a [UsageDial] (exposed for tests).
@visibleForTesting
List<(double, Color)>? paintedDialRings(CustomPainter? painter) =>
    painter is _RingsPainter ? painter.left : null;

class _RingsPainter extends CustomPainter {
  _RingsPainter(this.left);

  /// Percent left and color of each ring, outermost first.
  final List<(double, Color)> left;

  @override
  void paint(Canvas canvas, Size size) {
    final (stroke, gap) = _ringMetrics(size.shortestSide, left.length);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    var rect = (Offset.zero & size).deflate(stroke / 2);
    for (final (l, color) in left) {
      canvas.drawArc(rect, 0, 2 * math.pi, false, paint..color = Colors.white.withValues(alpha: 0.09));
      final sweep = 2 * math.pi * (l / 100).clamp(0, 1);
      if (sweep > 0) canvas.drawArc(rect, -math.pi / 2, sweep, false, paint..color = color);
      rect = rect.deflate(stroke + gap);
    }
  }

  @override
  bool shouldRepaint(_RingsPainter old) =>
      old.left.length != left.length || [for (var i = 0; i < left.length; i++) old.left[i] != left[i]].any((d) => d);
}

/// The card a hovered dial opens: per limit (the rings' first, in their order and color, then a
/// model's own) which limit it is, the percent left, when it starts over, and where it is heading
/// (when it runs out, if before).
class _UsageCard extends StatelessWidget {
  const _UsageCard({required this.usage, required this.limits, required this.now});

  final ProviderUsage usage;
  final List<UsageWindow> limits;
  final DateTime now;

  /// The card's widest, on a screen [width] wide.
  static double maxWidth(double width) => math.min(360, width - 16);

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final max = maxWidth(MediaQuery.sizeOf(context).width);
    return Material(
      type: MaterialType.transparency,
      child: Container(
        constraints: BoxConstraints(minWidth: math.min(240, max), maxWidth: max),
        padding: const EdgeInsets.fromLTRB(12, 10, 14, 10),
        decoration: BoxDecoration(
          color: const Color(0xF2141019),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white12),
          boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 16, offset: Offset(0, 4))],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(dimension: 16, child: ProviderLogo(usage.provider)),
                const SizedBox(width: 8),
                Text(usage.provider.label, style: t.labelLarge?.copyWith(color: Colors.white)),
              ],
            ),
            const SizedBox(height: 8),
            for (final w in limits) _row(context, l, t, w),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, AppLocalizations l, TextTheme t, UsageWindow w) {
    final left = w.leftAt(now);
    final p = w.projectAt(now);
    final color = paceColor(p.percent);
    final limit = switch (w.kind) {
      UsageKind.session => l.usageSessionLimit,
      UsageKind.week => l.usageWeekLimit,
      UsageKind.other => l.usageOtherLimit(((w.minutes ?? 0) / 60).round()),
    };
    final resets = w.resetsAt;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox.square(dimension: 14, child: CustomPaint(painter: _RingsPainter([(left, color)]))),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(w.scope == null ? limit : '${w.scope} · $limit',
                    style: t.bodySmall?.copyWith(color: Colors.white70)),
                if (resets != null && resets.isAfter(now))
                  Text(l.usageResets(_when(context, resets)),
                      style: t.bodySmall?.copyWith(color: Colors.white38, fontSize: 11)),
                if (_outlook(context, l, p) case final outlook?)
                  Text(outlook, style: t.bodySmall?.copyWith(color: color.withValues(alpha: 0.85), fontSize: 11)),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Text(l.usageLeft(left.round()),
              style: t.bodySmall?.copyWith(color: color, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  /// "proyección: 130 % al reiniciarse · se agota hacia las 17:20", or "límite alcanzado".
  String? _outlook(BuildContext context, AppLocalizations l, UsageProjection p) {
    if (p.spent) return l.usageSpent;
    final projected = p.projected;
    if (projected == null) return null;
    final runsOut = p.runsOutAt;
    final today = runsOut != null && DateUtils.isSameDay(runsOut.toLocal(), now);
    return [
      l.usageProjection(projected.round()),
      if (runsOut != null) today ? l.usageRunsOutAt(_when(context, runsOut)) : l.usageRunsOutOn(_when(context, runsOut)),
    ].join(' · ');
  }

  /// "14:00" today, "jue 14:00" this week, else "3 dic".
  String _when(BuildContext context, DateTime t) {
    final tag = Localizations.localeOf(context).toLanguageTag();
    final locale = DateFormat.localeExists(tag) ? tag : 'en';
    final local = t.toLocal();
    final days = DateTime.utc(local.year, local.month, local.day)
        .difference(DateTime.utc(now.year, now.month, now.day))
        .inDays;
    if (days == 0) return DateFormat.Hm(locale).format(local);
    if (days < 7) return DateFormat('E HH:mm', locale).format(local);
    return DateFormat.MMMd(locale).format(local);
  }
}

/// A provider's mark, drawn (not a bundled image): Claude's spark, OpenAI's knot for Codex and
/// Gemini's four-point star for Antigravity.
class ProviderLogo extends StatelessWidget {
  const ProviderLogo(this.provider, {super.key});

  final BrainProvider provider;

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _LogoPainter(provider));
}

class _LogoPainter extends CustomPainter {
  _LogoPainter(this.provider);

  final BrainProvider provider;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;
    switch (provider) {
      case BrainProvider.claude:
        _spark(canvas, c, r);
      case BrainProvider.codex:
        _knot(canvas, c, r);
      case BrainProvider.antigravity:
        _star(canvas, c, r);
    }
  }

  /// Claude: rounded rays of uneven length around the center.
  static void _spark(Canvas canvas, Offset c, double r) {
    final paint = Paint()
      ..color = const Color(0xFFD97757)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = r * 0.2;
    const lengths = [1.0, 0.78, 0.92, 0.72, 0.96, 0.8, 0.9, 0.74, 1.0, 0.82, 0.88, 0.76];
    for (var i = 0; i < lengths.length; i++) {
      final a = -math.pi / 2 + i * 2 * math.pi / lengths.length;
      final d = Offset(math.cos(a), math.sin(a));
      canvas.drawLine(c + d * r * 0.16, c + d * (r - paint.strokeWidth / 2) * lengths[i], paint);
    }
  }

  /// OpenAI: six rounded links turning around a hexagon.
  static void _knot(Canvas canvas, Offset c, double r) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.92)
      ..style = PaintingStyle.stroke
      ..strokeWidth = r * 0.11;
    final link = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(r * 0.12, -r * 0.42), width: r * 0.78, height: r * 0.62),
      Radius.circular(r * 0.31),
    );
    for (var i = 0; i < 6; i++) {
      canvas
        ..save()
        ..translate(c.dx, c.dy)
        ..rotate(i * math.pi / 3)
        ..drawRRect(link, paint)
        ..restore();
    }
  }

  /// Gemini: a four-point star with curved sides, blue to violet.
  static void _star(Canvas canvas, Offset c, double r) {
    final path = Path()
      ..moveTo(c.dx, c.dy - r)
      ..quadraticBezierTo(c.dx + r * 0.08, c.dy - r * 0.08, c.dx + r, c.dy)
      ..quadraticBezierTo(c.dx + r * 0.08, c.dy + r * 0.08, c.dx, c.dy + r)
      ..quadraticBezierTo(c.dx - r * 0.08, c.dy + r * 0.08, c.dx - r, c.dy)
      ..quadraticBezierTo(c.dx - r * 0.08, c.dy - r * 0.08, c.dx, c.dy - r)
      ..close();
    final paint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.bottomLeft,
        end: Alignment.topRight,
        colors: [Color(0xFF4796E3), Color(0xFF9177C7), Color(0xFFCA6673)],
      ).createShader(Rect.fromCircle(center: c, radius: r));
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_LogoPainter old) => old.provider != provider;
}
