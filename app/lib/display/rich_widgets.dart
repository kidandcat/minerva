/// Display widgets for the richer node types: steps (a timeline), checklist, callout (a note
/// or a quote), code, chart (bars or lines) and metric (a key number with a sparkline).
///
/// They take plain normalized props (see `NodeParser.normalizeProps`) and are drawn with the
/// display's theme and [DisplayScale], like the rest of the catalog.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'theme.dart';
import 'view_model.dart';

const Color _warn = Color(0xFFFBBF24);
const Color _info = Color(0xFF7DD3FC);

/// Colours of a chart's series, in order.
const List<Color> chartColors = [
  DisplayColors.accent,
  Color(0xFF38BDF8),
  DisplayColors.accentSecondary,
  Color(0xFF34D399),
  _warn,
  Color(0xFFFB7185),
];

TextStyle _mono(double s, {double size = 17, Color? color}) => TextStyle(
  fontFamily: 'Menlo',
  fontFamilyFallback: const ['SF Mono', 'Courier New', 'monospace'],
  fontSize: size * s,
  height: 1.45,
  color: color ?? const Color(0xFFE6E0F0),
);

/// A number for an axis or a bar: compact (12k, 3.4M) when big, at most two decimals.
String formatChartNumber(double v, {bool compact = false}) {
  final double a = v.abs();
  String trim(String x) => x.contains('.')
      ? x.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '')
      : x;
  if (compact && a >= 1e9) return '${trim((v / 1e9).toStringAsFixed(1))}B';
  if (compact && a >= 1e6) return '${trim((v / 1e6).toStringAsFixed(1))}M';
  if (compact && a >= 1e4) return '${trim((v / 1e3).toStringAsFixed(1))}k';
  if (v == v.roundToDouble()) return v.toInt().toString();
  return trim(v.toStringAsFixed(a < 1 ? 2 : (a < 100 ? 1 : 0)));
}

String _withUnit(String n, String? unit) {
  if (unit == null || unit.isEmpty) return n;
  if (const {r'$', '£', '¥'}.contains(unit)) return '$unit$n';
  if (unit == '%' || unit == '‰') return '$n$unit';
  return '$n $unit';
}

// ---------------------------------------------------------------------------
// Steps.

/// A vertical timeline: a marker per step (done, now, todo, error, or a plain dot) joined by
/// a line, with the title, an optional time on the right and an optional text below.
class DisplaySteps extends StatelessWidget {
  const DisplaySteps(this.items, {super.key});

  final List<Map<String, Object?>> items;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    final double marker = 30 * s;
    Color lineAfter(int i) =>
        items[i]['state'] == 'done' &&
            (i + 1 < items.length && items[i + 1]['state'] != 'todo')
        ? DisplayColors.positive.withValues(alpha: 0.55)
        : DisplayColors.border;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < items.length; i++)
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: marker,
                  child: Column(
                    children: [
                      _StepMarker(
                        state: items[i]['state'] as String?,
                        size: marker,
                      ),
                      if (i < items.length - 1)
                        Expanded(
                          child: Container(
                            width: 2.4 * s,
                            margin: EdgeInsets.symmetric(vertical: 4 * s),
                            decoration: BoxDecoration(
                              color: lineAfter(i),
                              borderRadius: BorderRadius.circular(2 * s),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                SizedBox(width: 20 * s),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(
                      bottom: i < items.length - 1 ? 22 * s : 0,
                    ),
                    child: _stepTexts(t, items[i]),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _stepTexts(DisplayText t, Map<String, Object?> it) {
    final double s = t.s;
    final String? state = it['state'] as String?;
    final String title = cellText(it['title']);
    final String? text = it['text'] as String?;
    final String? time = it['time'] as String?;
    final Color titleColor = switch (state) {
      'todo' => DisplayColors.textMuted,
      'error' => DisplayColors.negative,
      _ => DisplayColors.text,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // The title's first line is centred on the marker.
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: 30 * s),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: RichDisplayText(
                  title,
                  style: t.cardTitle.copyWith(
                    fontSize: 22 * s,
                    color: titleColor,
                    fontWeight: state == 'now'
                        ? FontWeight.w700
                        : FontWeight.w600,
                  ),
                ),
              ),
              if (time != null) ...[
                SizedBox(width: 16 * s),
                Text(
                  time,
                  style: t.bodyMuted.copyWith(
                    fontSize: 17 * s,
                    color: state == 'now'
                        ? DisplayColors.accent
                        : DisplayColors.textMuted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
        ),
        if (text != null && text.trim().isNotEmpty) ...[
          SizedBox(height: 4 * s),
          RichDisplayText(text, style: t.bodyMuted),
        ],
      ],
    );
  }
}

class _StepMarker extends StatelessWidget {
  const _StepMarker({required this.state, required this.size});

  final String? state;
  final double size;

  @override
  Widget build(BuildContext context) {
    final double s = DisplayScale.of(context);
    final (Color fill, Color border, IconData? icon) = switch (state) {
      'done' => (
        DisplayColors.positive,
        DisplayColors.positive,
        Icons.check_rounded,
      ),
      'error' => (
        DisplayColors.negative,
        DisplayColors.negative,
        Icons.close_rounded,
      ),
      'now' => (const Color(0x33A78BFA), DisplayColors.accent, null),
      'todo' => (Colors.transparent, DisplayColors.textFaint, null),
      _ => (Colors.transparent, Colors.transparent, null),
    };
    if (state == null) {
      // A plain timeline: a small dot, nothing that reads as a state.
      return SizedBox(
        width: size,
        height: size,
        child: Center(
          child: Container(
            width: size * 0.42,
            height: size * 0.42,
            decoration: BoxDecoration(
              color: DisplayColors.accent,
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0x55A78BFA), width: 4 * s),
            ),
          ),
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: border, width: 2.2 * s),
        boxShadow: state == 'now'
            ? [
                BoxShadow(
                  color: DisplayColors.accent.withValues(alpha: 0.45),
                  blurRadius: 14 * s,
                ),
              ]
            : null,
      ),
      alignment: Alignment.center,
      child: icon != null
          ? Icon(icon, size: size * 0.62, color: DisplayColors.background)
          : state == 'now'
          ? Container(
              width: size * 0.34,
              height: size * 0.34,
              decoration: const BoxDecoration(
                color: DisplayColors.accent,
                shape: BoxShape.circle,
              ),
            )
          : null,
    );
  }
}

// ---------------------------------------------------------------------------
// Checklist.

/// Items with a tick box, done ones ticked and dimmed; in two columns when long and wide.
class DisplayChecklist extends StatelessWidget {
  const DisplayChecklist(this.items, {super.key});

  final List<Map<String, Object?>> items;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    Widget item(Map<String, Object?> it) {
      final bool done = it['done'] == true;
      final double box = 26 * s;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: box,
            height: box,
            margin: EdgeInsets.only(top: 3 * s),
            decoration: BoxDecoration(
              color: done ? DisplayColors.positive : Colors.transparent,
              borderRadius: BorderRadius.circular(7 * s),
              border: Border.all(
                color: done ? DisplayColors.positive : DisplayColors.textFaint,
                width: 2 * s,
              ),
            ),
            child: done
                ? Icon(
                    Icons.check_rounded,
                    size: box * 0.78,
                    color: DisplayColors.background,
                  )
                : null,
          ),
          SizedBox(width: 16 * s),
          Expanded(
            child: RichDisplayText(
              cellText(it['text']),
              style: t.body.copyWith(
                fontSize: 21 * s,
                height: 1.4,
                color: done ? DisplayColors.textMuted : DisplayColors.text,
                decoration: done ? TextDecoration.lineThrough : null,
                decorationColor: DisplayColors.textFaint,
              ),
            ),
          ),
        ],
      );
    }

    return Container(
      decoration: panelDecoration(s),
      padding: EdgeInsets.symmetric(horizontal: 26 * s, vertical: 22 * s),
      child: LayoutBuilder(
        builder: (context, c) {
          final int cols = items.length > 6 && c.maxWidth > 860 * s ? 2 : 1;
          final double gap = 32 * s;
          final double w = (c.maxWidth - gap * (cols - 1)) / cols;
          // Column-major: the first half on the left, as a reader expects.
          final int perCol = (items.length / cols).ceil();
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var k = 0; k < cols; k++) ...[
                if (k > 0) SizedBox(width: gap),
                SizedBox(
                  width: w,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (
                        var i = k * perCol;
                        i < math.min((k + 1) * perCol, items.length);
                        i++
                      ) ...[
                        if (i > k * perCol) SizedBox(height: 14 * s),
                        item(items[i]),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Callout.

/// A highlighted note (info, ok, warn, error) with an icon, or a quote with its author.
class DisplayCallout extends StatelessWidget {
  const DisplayCallout({
    super.key,
    required this.text,
    this.title,
    this.tone = 'info',
    this.by,
  });

  final String text;
  final String? title;
  final String tone;
  final String? by;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    if (tone == 'quote') {
      return IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 4 * s,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(2 * s),
                gradient: const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [DisplayColors.accent, DisplayColors.accentSecondary],
                ),
              ),
            ),
            SizedBox(width: 28 * s),
            Expanded(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 1100 * s),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (title != null) ...[
                      Text(title!.toUpperCase(), style: t.label),
                      SizedBox(height: 10 * s),
                    ],
                    RichDisplayText(
                      text,
                      style: t.body.copyWith(
                        fontSize: 29 * s,
                        fontWeight: FontWeight.w300,
                        fontStyle: FontStyle.italic,
                        height: 1.4,
                      ),
                    ),
                    if (by != null) ...[
                      SizedBox(height: 14 * s),
                      Text(
                        '— $by',
                        style: t.bodyMuted.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }
    final (Color color, IconData icon) = switch (tone) {
      'ok' => (DisplayColors.positive, Icons.check_circle_outline_rounded),
      'warn' => (_warn, Icons.warning_amber_rounded),
      'error' => (DisplayColors.negative, Icons.error_outline_rounded),
      _ => (_info, Icons.info_outline_rounded),
    };
    return Container(
      padding: EdgeInsets.fromLTRB(24 * s, 20 * s, 28 * s, 20 * s),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(18 * s),
        border: Border.all(color: color.withValues(alpha: 0.45), width: 1.2),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 30 * s),
          SizedBox(width: 18 * s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (title != null) ...[
                  Padding(
                    padding: EdgeInsets.only(top: 1 * s),
                    child: RichDisplayText(
                      title!,
                      style: t.cardTitle.copyWith(fontSize: 22 * s),
                    ),
                  ),
                  SizedBox(height: 6 * s),
                ],
                DisplayParagraphs(
                  text,
                  style: t.body.copyWith(fontSize: 20 * s, height: 1.45),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Code.

final RegExp _codeToken = RegExp(
  r'((?<![:\w])//[^\n]*|/\*[\s\S]*?\*/|(?<![\w&])#(?![0-9a-fA-F]{3,8}\b)[^\n]*)'
  r'''|("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`[^`\n]*`)'''
  r'|\b(\d+(?:\.\d+)?)\b'
  r'|\b(if|else|elif|for|while|do|return|function|func|fn|def|class|struct|enum|impl|trait|'
  r'interface|extends|implements|import|from|export|default|package|use|const|let|var|final|'
  r'static|public|private|protected|async|await|yield|new|try|catch|except|finally|raise|throw|'
  r'switch|case|match|break|continue|in|of|is|not|and|or|with|as|lambda|pub|mut|go|defer|type|'
  r'true|false|null|nil|None|True|False|self|this|void|int|double|bool|String|echo|then|fi|done)\b',
);

/// Code in a monospace font on a dark panel, lightly highlighted (comments, strings,
/// numbers, keywords), wrapped rather than cut.
class DisplayCode extends StatelessWidget {
  const DisplayCode(this.code, {super.key, this.lang});

  final String code;
  final String? lang;

  static List<TextSpan> highlight(String code) {
    final spans = <TextSpan>[];
    var last = 0;
    for (final RegExpMatch m in _codeToken.allMatches(code)) {
      if (m.start > last) {
        spans.add(TextSpan(text: code.substring(last, m.start)));
      }
      final Color color = m.group(1) != null
          ? DisplayColors.textFaint
          : m.group(2) != null
          ? const Color(0xFF86EFAC)
          : m.group(3) != null
          ? const Color(0xFFFCD34D)
          : const Color(0xFFC4B5FD);
      spans.add(
        TextSpan(
          text: m.group(0),
          style: TextStyle(
            color: color,
            fontStyle: m.group(1) != null ? FontStyle.italic : null,
            fontWeight: m.group(4) != null ? FontWeight.w600 : null,
          ),
        ),
      );
      last = m.end;
    }
    if (last < code.length) spans.add(TextSpan(text: code.substring(last)));
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final double s = DisplayScale.of(context);
    final t = DisplayText.of(context);
    final String text = code
        .replaceAll('\t', '    ')
        .replaceAll(RegExp(r'\s+$'), '');
    return Container(
      width: double.infinity,
      padding: EdgeInsets.fromLTRB(24 * s, 18 * s, 24 * s, 20 * s),
      decoration: BoxDecoration(
        color: const Color(0xFF0B0812),
        borderRadius: BorderRadius.circular(14 * s),
        border: Border.all(color: DisplayColors.border, width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (lang != null && lang!.trim().isNotEmpty) ...[
            Text(
              lang!.toUpperCase(),
              style: t.label.copyWith(
                color: DisplayColors.accent,
                fontSize: 13 * s,
              ),
            ),
            SizedBox(height: 10 * s),
          ],
          Text.rich(
            TextSpan(style: _mono(s), children: highlight(text)),
            softWrap: true,
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Metric and sparkline.

/// A small line of how a number went, filled below; green when it ends up, red when down
/// (or as the [delta] says).
class Sparkline extends StatelessWidget {
  const Sparkline(this.values, {super.key, required this.height, this.delta});

  final List<double> values;
  final double height;
  final String? delta;

  @override
  Widget build(BuildContext context) {
    final String d = (delta ?? '').trim();
    final bool down = d.isNotEmpty
        ? d.startsWith('-') || d.startsWith('−') || d.startsWith('▼')
        : values.last < values.first;
    final bool up = d.isNotEmpty
        ? d.startsWith('+') || d.startsWith('▲')
        : values.last > values.first;
    final Color color = down
        ? DisplayColors.negative
        : up
        ? DisplayColors.positive
        : DisplayColors.accent;
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SparkPainter(values, color, DisplayScale.of(context)),
      ),
    );
  }
}

class _SparkPainter extends CustomPainter {
  _SparkPainter(this.values, this.color, this.s);

  final List<double> values;
  final Color color;
  final double s;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final double lo = values.reduce(math.min);
    final double hi = values.reduce(math.max);
    final double span = hi - lo == 0 ? 1 : hi - lo;
    final double inset = 5 * s;
    Offset at(int i) => Offset(
      inset + (size.width - 2 * inset) * i / (values.length - 1),
      inset + (size.height - 2 * inset) * (1 - (values[i] - lo) / span),
    );
    final Path line = Path()..moveTo(at(0).dx, at(0).dy);
    for (var i = 1; i < values.length; i++) {
      line.lineTo(at(i).dx, at(i).dy);
    }
    final Path area = Path.from(line)
      ..lineTo(at(values.length - 1).dx, size.height)
      ..lineTo(at(0).dx, size.height)
      ..close();
    canvas.drawPath(
      area,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: 0.28), color.withValues(alpha: 0)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.6 * s
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(at(values.length - 1), 4.5 * s, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_SparkPainter old) =>
      old.values != values || old.color != color || old.s != s;
}

/// One key number, big, with its label, change, caption and a wide sparkline beside it (or
/// below it on narrow screens).
class DisplayMetric extends StatelessWidget {
  const DisplayMetric({
    super.key,
    required this.label,
    required this.value,
    this.delta,
    this.caption,
    this.spark = const [],
  });

  final String label;
  final String value;
  final String? delta;
  final String? caption;
  final List<double> spark;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    final Widget texts = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label.isNotEmpty) ...[
          Text(
            label.toUpperCase(),
            style: t.label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          SizedBox(height: 10 * s),
        ],
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value.trim().isEmpty ? '—' : value,
            style: t.statValue.copyWith(fontSize: 76 * s, height: 1.05),
          ),
        ),
        if (delta != null) ...[SizedBox(height: 8 * s), DisplayDelta(delta!)],
        if (caption != null) ...[
          SizedBox(height: 10 * s),
          RichDisplayText(caption!, style: t.bodyMuted),
        ],
      ],
    );
    return Container(
      padding: EdgeInsets.all(30 * s),
      decoration: panelDecoration(s),
      child: LayoutBuilder(
        builder: (context, c) {
          if (spark.length < 2) return texts;
          if (c.maxWidth < 640 * s) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                texts,
                SizedBox(height: 18 * s),
                Sparkline(spark, height: 90 * s, delta: delta),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: c.maxWidth * 0.42),
                child: texts,
              ),
              SizedBox(width: 36 * s),
              Expanded(
                child: Sparkline(spark, height: 130 * s, delta: delta),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// A change such as "+12%" or "-3": green with an up arrow, red with a down arrow, or muted.
class DisplayDelta extends StatelessWidget {
  const DisplayDelta(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final String v = text.trim();
    final bool down =
        v.startsWith('-') || v.startsWith('−') || v.startsWith('▼');
    final bool up = v.startsWith('+') || v.startsWith('▲');
    final Color color = down
        ? DisplayColors.negative
        : up
        ? DisplayColors.positive
        : DisplayColors.textMuted;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (up || down) ...[
          Icon(
            down ? Icons.arrow_downward_rounded : Icons.arrow_upward_rounded,
            color: color,
            size: 20 * t.s,
          ),
          SizedBox(width: 4 * t.s),
        ],
        Flexible(
          child: Text(
            v.replaceFirst(RegExp(r'^[▲▼]\s*'), ''),
            style: t.bodyMuted.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Chart.

/// A bar chart (vertical, or horizontal rows when the labels are long) or a line chart, of
/// one or more series, with a light grid, axis numbers, labels and a legend.
class DisplayChart extends StatelessWidget {
  const DisplayChart({
    super.key,
    required this.kind,
    required this.labels,
    required this.series,
    this.unit,
    this.height,
  });

  final String kind;
  final List<String> labels;
  final List<({String? name, List<double> values})> series;
  final String? unit;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    if (series.isEmpty) return const SizedBox.shrink();
    final int n = series.map((e) => e.values.length).reduce(math.max);
    final bool horizontal =
        kind == 'hbar' ||
        (kind == 'bar' &&
            series.length == 1 &&
            n <= 16 &&
            labels.any((l) => l.length > 12));
    final bool legend = series.length > 1 || series.first.name != null;
    return Container(
      padding: EdgeInsets.fromLTRB(26 * s, 22 * s, 26 * s, 18 * s),
      decoration: panelDecoration(s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (legend) ...[
            Wrap(
              spacing: 22 * s,
              runSpacing: 8 * s,
              children: [
                for (var i = 0; i < series.length; i++)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 14 * s,
                        height: 14 * s,
                        decoration: BoxDecoration(
                          color: chartColors[i % chartColors.length],
                          borderRadius: BorderRadius.circular(4 * s),
                        ),
                      ),
                      SizedBox(width: 8 * s),
                      Text(
                        series[i].name ?? '${i + 1}',
                        style: t.bodyMuted.copyWith(fontSize: 17 * s),
                      ),
                    ],
                  ),
              ],
            ),
            SizedBox(height: 16 * s),
          ],
          if (horizontal)
            _bars(t, series.first.values)
          else
            SizedBox(
              height: (height ?? 320) * s,
              child: CustomPaint(
                painter: _ChartPainter(
                  line: kind == 'line',
                  labels: labels,
                  series: [for (final e in series) e.values],
                  unit: unit,
                  s: s,
                  family: DisplayText.family,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Horizontal bars: a row per value, its label on the left and the number after the bar.
  Widget _bars(DisplayText t, List<double> values) {
    final double s = t.s;
    final double hi = values.map((v) => v.abs()).fold(0.0, math.max);
    return LayoutBuilder(
      builder: (context, c) {
        final TextStyle labelStyle = t.bodyMuted.copyWith(
          fontSize: 18 * s,
          color: DisplayColors.text,
        );
        double widest = 0;
        for (var i = 0; i < values.length; i++) {
          final p = TextPainter(
            text: TextSpan(
              text: i < labels.length ? labels[i] : '${i + 1}',
              style: labelStyle,
            ),
            textDirection: TextDirection.ltr,
            maxLines: 1,
          )..layout();
          widest = math.max(widest, p.width);
          p.dispose();
        }
        final double labelW = math.min(widest + 2 * s, c.maxWidth * 0.4);
        final double valueW = 96 * s;
        final double barRoom = math.max(
          0,
          c.maxWidth - labelW - valueW - 32 * s,
        );
        return Column(
          children: [
            for (var i = 0; i < values.length; i++) ...[
              if (i > 0) SizedBox(height: 12 * s),
              Row(
                children: [
                  SizedBox(
                    width: labelW,
                    child: Text(
                      i < labels.length ? labels[i] : '${i + 1}',
                      style: labelStyle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  SizedBox(width: 16 * s),
                  Container(
                    width: hi == 0
                        ? 2 * s
                        : math.max(2 * s, barRoom * values[i].abs() / hi),
                    height: 24 * s,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6 * s),
                      gradient: LinearGradient(
                        colors: values[i] < 0
                            ? [
                                DisplayColors.negative.withValues(alpha: 0.7),
                                DisplayColors.negative,
                              ]
                            : const [
                                DisplayColors.accentDim,
                                DisplayColors.accent,
                              ],
                      ),
                    ),
                  ),
                  SizedBox(width: 12 * s),
                  Flexible(
                    child: Text(
                      _withUnit(formatChartNumber(values[i]), unit),
                      style: t.value.copyWith(
                        fontSize: 18 * s,
                        color: DisplayColors.text,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

class _ChartPainter extends CustomPainter {
  _ChartPainter({
    required this.line,
    required this.labels,
    required this.series,
    required this.unit,
    required this.s,
    required this.family,
  });

  final bool line;
  final List<String> labels;
  final List<List<double>> series;
  final String? unit;
  final double s;
  final String? family;

  TextPainter _text(String text, double size, Color color, {double? maxW}) {
    final p = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontFamily: family,
          fontSize: size * s,
          color: color,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: maxW ?? double.infinity);
    return p;
  }

  static double _nice(double x) {
    if (x <= 0) return 1;
    final double e = math.pow(10, (math.log(x) / math.ln10).floor()).toDouble();
    final double f = x / e;
    return (f <= 1
            ? 1
            : f <= 2
            ? 2
            : f <= 2.5
            ? 2.5
            : f <= 5
            ? 5
            : 10) *
        e;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final List<double> all = [for (final v in series) ...v];
    if (all.isEmpty) return;
    final int n = series.map((v) => v.length).reduce(math.max);
    double lo = all.reduce(math.min);
    double hi = all.reduce(math.max);
    if (!line || lo > 0 && lo < (hi - lo) * 0.6) lo = math.min(lo, 0);
    if (!line) hi = math.max(hi, 0);
    if (hi == lo) {
      hi += hi == 0 ? 1 : hi.abs() * 0.1;
      lo -= lo == 0 ? 0 : lo.abs() * 0.1;
    }
    final double step = _nice((hi - lo) / 4);
    lo = (lo / step).floor() * step;
    hi = (hi / step).ceil() * step;

    final List<TextPainter> ticks = [
      for (double v = lo; v <= hi + step / 2; v += step)
        _text(
          _withUnit(formatChartNumber(v, compact: true), unit),
          14,
          DisplayColors.textFaint,
        ),
    ];
    final double axisW = ticks.map((p) => p.width).reduce(math.max) + 12 * s;
    final double labelH = 26 * s;
    final double top = 18 * s;
    // A single line ends with its last value written after it.
    final TextPainter? last =
        line && series.length == 1 && series.first.isNotEmpty
        ? _text(
            _withUnit(formatChartNumber(series.first.last), unit),
            15,
            DisplayColors.text,
          )
        : null;
    final Rect plot = Rect.fromLTRB(
      axisW,
      top,
      size.width - (last == null ? 0 : last.width + 14 * s),
      size.height - labelH,
    );
    double y(double v) => plot.bottom - (v - lo) / (hi - lo) * plot.height;

    final Paint grid = Paint()
      ..color = DisplayColors.border
      ..strokeWidth = 1;
    for (var i = 0; i < ticks.length; i++) {
      final double v = lo + step * i;
      final double yy = y(v);
      canvas.drawLine(Offset(plot.left, yy), Offset(plot.right, yy), grid);
      ticks[i].paint(
        canvas,
        Offset(axisW - 12 * s - ticks[i].width, yy - ticks[i].height / 2),
      );
      ticks[i].dispose();
    }
    if (lo < 0 && hi > 0) {
      canvas.drawLine(
        Offset(plot.left, y(0)),
        Offset(plot.right, y(0)),
        Paint()
          ..color = DisplayColors.borderStrong
          ..strokeWidth = 1.2,
      );
    }

    final double slot = plot.width / n;
    double cx(int i) => line && n > 1
        ? plot.left + 12 * s + (plot.width - 24 * s) * i / (n - 1)
        : plot.left + slot * (i + 0.5);

    // Labels under the axis, thinned out when they would collide.
    if (labels.isNotEmpty) {
      final double widest = labels
          .take(n)
          .map((l) => _text(l, 14, DisplayColors.textMuted).width)
          .fold(0.0, math.max);
      final double room = line && n > 1
          ? (plot.width - 24 * s) / (n - 1)
          : slot;
      final int every = math.max(1, ((widest + 12 * s) / room).ceil());
      for (var i = 0; i < math.min(n, labels.length); i += every) {
        final TextPainter p = _text(
          labels[i],
          14,
          DisplayColors.textMuted,
          maxW: room * every - 6 * s,
        );
        double x = cx(i) - p.width / 2;
        x = x.clamp(0, size.width - p.width);
        p.paint(canvas, Offset(x, plot.bottom + 8 * s));
        p.dispose();
      }
    }

    if (line) {
      for (var k = 0; k < series.length; k++) {
        final List<double> v = series[k];
        if (v.isEmpty) continue;
        final Color color = chartColors[k % chartColors.length];
        final Path path = Path()..moveTo(cx(0), y(v[0]));
        for (var i = 1; i < v.length; i++) {
          path.lineTo(cx(i), y(v[i]));
        }
        if (series.length == 1 && v.length > 1) {
          final Path area = Path.from(path)
            ..lineTo(cx(v.length - 1), plot.bottom)
            ..lineTo(cx(0), plot.bottom)
            ..close();
          canvas.drawPath(
            area,
            Paint()
              ..shader = LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  color.withValues(alpha: 0.25),
                  color.withValues(alpha: 0),
                ],
              ).createShader(plot),
          );
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3 * s
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round,
        );
        if (v.length <= 16) {
          for (var i = 0; i < v.length; i++) {
            canvas.drawCircle(
              Offset(cx(i), y(v[i])),
              4.5 * s,
              Paint()..color = DisplayColors.background,
            );
            canvas.drawCircle(
              Offset(cx(i), y(v[i])),
              4.5 * s,
              Paint()
                ..color = color
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2.4 * s,
            );
          }
        }
        if (last != null) {
          final Offset at = Offset(cx(v.length - 1), y(v.last));
          last.paint(
            canvas,
            Offset(
              at.dx + 10 * s,
              (at.dy - last.height / 2).clamp(0, size.height - last.height),
            ),
          );
          last.dispose();
        }
      }
      return;
    }

    final int m = series.length;
    final double group = slot * (m == 1 ? 0.62 : 0.78);
    final double barW = group / m;
    final bool values = m == 1 && n <= 24;
    for (var k = 0; k < m; k++) {
      final Color color = chartColors[k % chartColors.length];
      for (var i = 0; i < series[k].length; i++) {
        final double v = series[k][i];
        final double x = cx(i) - group / 2 + barW * k;
        final double y0 = y(math.max(lo, 0));
        final double y1 = y(v);
        final Rect r = Rect.fromLTRB(
          x + (m > 1 ? 1.5 * s : 0),
          math.min(y0, y1),
          x + barW - (m > 1 ? 1.5 * s : 0),
          math.max(y0, y1),
        );
        final Radius rad = Radius.circular(math.min(6 * s, r.width / 3));
        canvas.drawRRect(
          v >= 0
              ? RRect.fromRectAndCorners(r, topLeft: rad, topRight: rad)
              : RRect.fromRectAndCorners(r, bottomLeft: rad, bottomRight: rad),
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: v < 0
                  ? [
                      DisplayColors.negative.withValues(alpha: 0.6),
                      DisplayColors.negative,
                    ]
                  : [color, color.withValues(alpha: 0.55)],
            ).createShader(r),
        );
        if (values) {
          final TextPainter p = _text(
            _withUnit(formatChartNumber(v, compact: slot < 60 * s), unit),
            14,
            DisplayColors.text,
          );
          if (p.width <= slot - 4 * s) {
            p.paint(
              canvas,
              Offset(
                cx(i) - p.width / 2,
                v >= 0 ? r.top - p.height - 4 * s : r.bottom + 4 * s,
              ),
            );
          }
          p.dispose();
        }
      }
    }
  }

  @override
  bool shouldRepaint(_ChartPainter old) =>
      old.line != line ||
      old.labels != labels ||
      old.series != series ||
      old.unit != unit ||
      old.s != s;
}
