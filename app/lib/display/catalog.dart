/// genui catalog of Minerva's high-level components (A2UI custom catalog).
///
/// Each [CatalogItem] renders one node type of our compact tool schema with
/// the display's dark theme. Selectable items show ordinal badges and report
/// taps through `dispatchEvent` as A2UI user actions.
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:genui/genui.dart';
import 'package:json_schema_builder/json_schema_builder.dart';

import 'form_widgets.dart';
import 'graph_widgets.dart';
import 'html_widgets.dart';
import 'rich_widgets.dart';
import 'theme.dart';
import 'video_widgets.dart';
import 'view_model.dart';

const String displayCatalogId = 'https://minerva.dev/catalogs/display_v0.json';

typedef _Json = Map<String, Object?>;

/// User action names dispatched by catalog widgets.
abstract final class DisplayActions {
  static const String tap = 'tap';
  static const String press = 'press';
  static const String submit = 'submit';
  static const String cancel = 'cancel';

  /// `minerva.send(...)` from a custom HTML page; context {text}.
  static const String message = 'message';

  /// A graph node tapped; context {node, step}.
  static const String node = 'node';
}

void _dispatch(CatalogItemContext ctx, String name, [int index = 0]) {
  ctx.dispatchEvent(
    UserActionEvent(
      name: name,
      sourceComponentId: ctx.id,
      context: {'index': index},
    ),
  );
}

Schema _schema(String description, List<String> props) => S.object(
  description: description,
  properties: {for (final p in props) p: S.any()},
);

CatalogItem _item(
  String type,
  String description,
  List<String> props,
  Widget Function(CatalogItemContext ctx, _Json data) build,
) {
  return CatalogItem(
    name: catalogNames[type]!,
    dataSchema: _schema(description, props),
    widgetBuilder: (ctx) => build(ctx, ctx.data as _Json),
  );
}

/// The catalog used by every display surface.
final Catalog displayCatalog = Catalog([
  _item('heading', 'Section heading.', ['text', 'level'], _heading),
  _item('text', 'Paragraph with inline emphasis.', ['text'], _text),
  _item('cards', 'Selectable cards.', ['items', 'layout', 'ord'], _cards),
  _item('table', 'Table with selectable rows.', [
    'columns',
    'rows',
    'ord',
  ], _table),
  _item('stats', 'Stat tiles.', ['items'], _stats),
  _item('steps', 'Timeline of steps.', ['items'], _steps),
  _item('checklist', 'Checklist.', ['items'], _checklist),
  _item('callout', 'Note or quote.', ['text', 'title', 'tone', 'by'], _callout),
  _item('code', 'Code block.', ['text', 'lang'], _code),
  _item('chart', 'Bar or line chart.', [
    'kind',
    'labels',
    'series',
    'unit',
    'height',
  ], _chart),
  _item('metric', 'Key metric.', [
    'label',
    'value',
    'delta',
    'caption',
    'spark',
  ], _metric),
  _item('kv', 'Key-value list.', ['items'], _keyValue),
  _item('chips', 'Selectable chips.', ['items', 'ord'], _chips),
  _item('buttons', 'Action buttons.', ['items', 'ord'], _buttons),
  _item('progress', 'Progress bar.', ['value', 'label'], _progress),
  _item('image', 'Image.', ['url', 'caption', 'height'], _image),
  _item('video', 'Video player.', ['url', 'caption', 'loop', 'full'], _video),
  _item('html', 'Custom HTML page.', [
    'html',
    'dataJson',
    'height',
    'fill',
  ], _html),
  _item('graph', 'Graph diagram.', ['graph', 'height'], _graph),
  _item('divider', 'Divider.', [], _divider),
  _item('row', 'Horizontal layout.', ['children', 'cols', 'grow'], _row),
  _item('column', 'Vertical layout.', ['children', 'fill', 'grow'], _column),
  _item('grid', 'Grid layout.', ['children', 'cols'], _grid),
  _item('form', 'Form.', [
    'title',
    'intro',
    'submit',
    'fields',
    'ord',
    'submitted',
    'cancel',
    'vault',
    'vaultDescription',
  ], _form),
], catalogId: displayCatalogId);

// ---------------------------------------------------------------------------
// Helpers.

List<Object?> _list(Object? v) => v is List ? v : const [];
String _s(Object? v) => cellText(v);
int _ord(_Json data) => (data['ord'] as num?)?.toInt() ?? 0;

/// Image from https/http, file:// or an absolute path.
Widget displayImage(
  String url, {
  BoxFit fit = BoxFit.cover,
  double? width,
  double? height,
}) {
  Widget placeholder() => Container(
    width: width,
    height: height,
    color: DisplayColors.surfaceHigh,
    alignment: Alignment.center,
    child: const Icon(
      Icons.image_not_supported_outlined,
      color: DisplayColors.textFaint,
    ),
  );
  final String u = url.trim();
  if (u.startsWith('file://') || u.startsWith('/')) {
    final String path = u.startsWith('file://') ? Uri.parse(u).toFilePath() : u;
    return Image.file(
      File(path),
      fit: fit,
      width: width,
      height: height,
      errorBuilder: (_, _, _) => placeholder(),
    );
  }
  if (!u.startsWith('http://') && !u.startsWith('https://')) {
    return placeholder();
  }
  return Image.network(
    u,
    fit: fit,
    width: width,
    height: height,
    errorBuilder: (_, _, _) => placeholder(),
    frameBuilder: (context, child, frame, sync) => AnimatedOpacity(
      opacity: sync || frame != null ? 1 : 0,
      duration: const Duration(milliseconds: 300),
      child: child,
    ),
  );
}

// ---------------------------------------------------------------------------
// Text.

Widget _heading(CatalogItemContext ctx, _Json data) {
  final t = DisplayText.of(ctx.buildContext);
  final int level = (data['level'] as num?)?.toInt() ?? 1;
  final double s = t.s;
  return Padding(
    padding: EdgeInsets.only(top: 8 * s),
    child: RichDisplayText(
      _s(data['text']),
      style: level <= 1 ? t.heading : t.headingSmall,
    ),
  );
}

Widget _text(CatalogItemContext ctx, _Json data) {
  final t = DisplayText.of(ctx.buildContext);
  return ConstrainedBox(
    // Keep long paragraphs at a readable line length.
    constraints: BoxConstraints(maxWidth: 1100 * t.s),
    child: DisplayParagraphs(_s(data['text']), style: t.body),
  );
}

// ---------------------------------------------------------------------------
// Cards.

Widget _cards(CatalogItemContext ctx, _Json data) {
  final List<_Json> items = [
    for (final Object? it in _list(data['items']))
      if (it is Map) it.cast<String, Object?>(),
  ];
  if (items.isEmpty) return const SizedBox.shrink();
  final int ord = _ord(data);
  final String? layout = data['layout'] as String?;
  final bool grid =
      layout == 'grid' ||
      (layout == null && items.any((c) => c['image'] != null));
  return _CardsView(
    items: items,
    ord: ord,
    grid: grid,
    onTap: (i) => _dispatch(ctx, DisplayActions.tap, i),
  );
}

class _CardsView extends StatelessWidget {
  const _CardsView({
    required this.items,
    required this.ord,
    required this.grid,
    required this.onTap,
  });

  final List<_Json> items;
  final int ord;
  final bool grid;
  final void Function(int index) onTap;

  @override
  Widget build(BuildContext context) {
    final double s = DisplayScale.of(context);
    final double gap = 22 * s;
    if (!grid) {
      return LayoutBuilder(
        builder: (context, constraints) {
          // On narrow screens (the phone) the image shrinks to a thumbnail and the value
          // goes under the title, so the title keeps its room.
          final bool narrow = constraints.maxWidth < 600 * s;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) SizedBox(height: 14 * s),
                _CardTile(
                  data: items[i],
                  number: ord > 0 ? ord + i : null,
                  grid: false,
                  narrow: narrow,
                  onTap: () => onTap(i),
                ),
              ],
            ],
          );
        },
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final double w = constraints.maxWidth;
        final int cols = ((w + gap) / (340 * s + gap)).floor().clamp(1, 4);
        final double itemW = (w - gap * (cols - 1)) / cols;
        // Images are capped in height, so a grid shows more than one row of cards.
        final double imageH = math.min(itemW * 10 / 16, 170 * s);
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (var i = 0; i < items.length; i++)
              SizedBox(
                width: itemW,
                child: _CardTile(
                  data: items[i],
                  number: ord > 0 ? ord + i : null,
                  grid: true,
                  imageHeight: imageH,
                  onTap: () => onTap(i),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _CardTile extends StatelessWidget {
  const _CardTile({
    required this.data,
    required this.number,
    required this.grid,
    required this.onTap,
    this.narrow = false,
    this.imageHeight,
  });

  final _Json data;
  final int? number;
  final bool grid;
  final VoidCallback onTap;

  /// List cards on a narrow screen: thumbnail image, value under the title.
  final bool narrow;

  /// Height of a grid card's image.
  final double? imageHeight;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    final String? image = data['image'] as String?;
    final String? subtitle = data['subtitle'] as String?;
    final String? body = data['body'] as String?;
    final String? value = data['value'] as String?;

    final Widget texts = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: RichDisplayText(
                _s(data['title']),
                style: t.cardTitle,
                maxLines: grid ? 2 : 3,
              ),
            ),
            if (value != null && !narrow) ...[
              SizedBox(width: 16 * s),
              Text(value, style: t.value),
            ],
          ],
        ),
        if (value != null && narrow) ...[
          SizedBox(height: 4 * s),
          Text(value, style: t.value),
        ],
        if (subtitle != null) ...[
          SizedBox(height: 6 * s),
          RichDisplayText(subtitle, style: t.bodyMuted, maxLines: 2),
        ],
        if (body != null) ...[
          SizedBox(height: 10 * s),
          RichDisplayText(
            body,
            style: t.body.copyWith(fontSize: 19 * s),
            maxLines: grid ? 4 : 6,
          ),
        ],
      ],
    );

    return Selectable(
      onTap: onTap,
      builder: (context, hover) {
        final double radius = 18 * s;
        final Widget badge = number == null
            ? const SizedBox.shrink()
            : OrdinalBadge(
                number!,
                filled: hover,
                solid: grid && image != null,
              );
        Widget content;
        if (grid) {
          content = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (image != null)
                ClipRRect(
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(radius - 1),
                  ),
                  child: imageHeight != null
                      ? SizedBox(
                          height: imageHeight,
                          child: displayImage(image),
                        )
                      : AspectRatio(
                          aspectRatio: 16 / 10,
                          child: displayImage(image),
                        ),
                ),
              Padding(
                // Without an image the badge sits above the title, not on it.
                padding: EdgeInsets.fromLTRB(
                  20 * s,
                  (image == null && number != null ? 60 : 20) * s,
                  20 * s,
                  20 * s,
                ),
                child: texts,
              ),
            ],
          );
          content = Stack(
            children: [
              content,
              if (number != null)
                Positioned(left: 14 * s, top: 14 * s, child: badge),
            ],
          );
        } else {
          content = Padding(
            padding: narrow
                ? EdgeInsets.symmetric(horizontal: 16 * s, vertical: 16 * s)
                : EdgeInsets.symmetric(horizontal: 22 * s, vertical: 18 * s),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (number != null) ...[
                  badge,
                  SizedBox(width: (narrow ? 12 : 20) * s),
                ],
                if (image != null) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12 * s),
                    child: narrow
                        ? displayImage(image, width: 84 * s, height: 84 * s)
                        : displayImage(image, width: 132 * s, height: 88 * s),
                  ),
                  SizedBox(width: (narrow ? 14 : 22) * s),
                ],
                Expanded(child: texts),
              ],
            ),
          );
        }
        return AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          decoration: panelDecoration(s, highlight: hover),
          child: content,
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Table.

final RegExp _numeric = RegExp(
  r'^[-+−±~≈]?\s?[€$£¥]?\s?[\d.,\s]*\d[\d.,\s]*\s?'
  r'(%|‰|€|\$|£|¥|x|×|k|K|M|B|bn|h|min|ms|s|d|m|km|cm|mm|kg|g|l|L|ml|W|kW|kWh|°|°C|°F|'
  r'B|KB|MB|GB|TB|kB|Mbps|Gbps|fps|pts?|ud|uds)?$',
);

Widget _table(CatalogItemContext ctx, _Json data) {
  final List<String> columns = [for (final c in _list(data['columns'])) _s(c)];
  final List<List<String>> rows = [
    for (final r in _list(data['rows']))
      if (r is List) [for (final c in r) _s(c)],
  ];
  return _TableView(
    columns: columns,
    rows: rows,
    ord: _ord(data),
    onTap: (i) => _dispatch(ctx, DisplayActions.tap, i),
  );
}

class _TableView extends StatelessWidget {
  const _TableView({
    required this.columns,
    required this.rows,
    required this.ord,
    required this.onTap,
  });

  final List<String> columns;
  final List<List<String>> rows;
  final int ord;
  final void Function(int) onTap;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    int nCols = columns.length;
    for (final r in rows) {
      if (r.length > nCols) nCols = r.length;
    }
    if (nCols == 0) return const SizedBox.shrink();
    final List<bool> numericCol = List.generate(nCols, (j) {
      final cells = [
        for (final r in rows)
          if (j < r.length && r[j].isNotEmpty) r[j],
      ];
      return cells.isNotEmpty && cells.every(_numeric.hasMatch);
    });
    final double badgeW = 56 * s;
    final hPad = EdgeInsets.symmetric(horizontal: 24 * s);

    return LayoutBuilder(
      builder: (context, constraints) {
        // Too narrow for side-by-side columns (the phone): one block per row.
        if (nCols > 2 && constraints.maxWidth < nCols * 150 * s) {
          return _stacked(t, nCols, numericCol);
        }
        final double room =
            constraints.maxWidth - hPad.horizontal - (ord > 0 ? badgeW : 0);
        final List<double> widths = _widths(t, nCols, room);
        final List<int> flex = [
          for (final w in widths) math.max(1, (w * 10).round()),
        ];
        return _columns(t, nCols, flex, numericCol, badgeW, hPad);
      },
    );
  }

  /// Column widths for [room]: each column's natural width (its widest cell on one line);
  /// when they do not all fit, the narrow ones keep theirs and the wide ones share the rest
  /// evenly (wrapping), so short codes and numbers never wrap next to a long description.
  List<double> _widths(DisplayText t, int nCols, double room) {
    final double s = t.s;
    final double gap = 18 * s;
    double measure(String text, TextStyle style) {
      final painter = TextPainter(
        text: TextSpan(text: _plain(text), style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final double w = painter.width;
      painter.dispose();
      return w;
    }

    final List<double> natural = List.generate(nCols, (j) {
      double w = j < columns.length
          ? measure(columns[j].toUpperCase(), t.label)
          : 0;
      for (final r in rows.take(60)) {
        if (j < r.length) w = math.max(w, measure(r[j], t.cell));
      }
      return math.max(w, 24 * s) + gap;
    });
    final double total = natural.fold(0, (a, b) => a + b);
    if (total <= room || room <= 0) return natural;
    // Max-min fair shares: the narrowest columns first take what they need.
    final List<double> widths = List.filled(nCols, 0);
    final List<int> order = List.generate(nCols, (j) => j)
      ..sort((a, b) => natural[a].compareTo(natural[b]));
    double left = room;
    for (var k = 0; k < nCols; k++) {
      final int j = order[k];
      final double share = left / (nCols - k);
      if (natural[j] <= share) {
        widths[j] = natural[j];
        left -= natural[j];
      } else {
        for (var m = k; m < nCols; m++) {
          widths[order[m]] = share;
        }
        break;
      }
    }
    return widths;
  }

  static String _plain(String text) =>
      text.replaceAll('**', '').replaceAll('`', '');

  /// Each row as a block: the first cell as its title (with a numeric last column beside it)
  /// and the other cells as "COLUMN  value" lines.
  Widget _stacked(DisplayText t, int nCols, List<bool> numericCol) {
    final double s = t.s;
    final int? side = numericCol[nCols - 1] ? nCols - 1 : null;
    String cell(List<String> r, int j) => j < r.length ? r[j] : '';
    return Container(
      decoration: panelDecoration(s),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < rows.length; i++)
            Selectable(
              onTap: () => onTap(i),
              builder: (context, hover) => AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: EdgeInsets.symmetric(
                  horizontal: 18 * s,
                  vertical: 14 * s,
                ),
                decoration: BoxDecoration(
                  color: hover
                      ? const Color(0x1AA78BFA)
                      : (i.isOdd ? const Color(0x08FFFFFF) : null),
                  border: i == 0
                      ? null
                      : const Border(
                          top: BorderSide(
                            color: DisplayColors.border,
                            width: 0.6,
                          ),
                        ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (ord > 0) ...[
                      OrdinalBadge(ord + i, filled: hover),
                      SizedBox(width: 12 * s),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Text(
                                  cell(rows[i], 0),
                                  style: t.cell.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              if (side != null) ...[
                                SizedBox(width: 12 * s),
                                Text(cell(rows[i], side), style: t.cell),
                              ],
                            ],
                          ),
                          for (var j = 1; j < nCols; j++)
                            if (j != side && cell(rows[i], j).isNotEmpty)
                              Padding(
                                padding: EdgeInsets.only(top: 4 * s),
                                child: Text.rich(
                                  TextSpan(
                                    children: [
                                      if (j < columns.length)
                                        TextSpan(
                                          text: '${columns[j].toUpperCase()}  ',
                                          style: t.label,
                                        ),
                                      TextSpan(text: cell(rows[i], j)),
                                    ],
                                  ),
                                  style: t.bodyMuted,
                                ),
                              ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _columns(
    DisplayText t,
    int nCols,
    List<int> flex,
    List<bool> numericCol,
    double badgeW,
    EdgeInsets hPad,
  ) {
    final double s = t.s;

    Widget cells(List<String> values, TextStyle style) => Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var j = 0; j < nCols; j++)
          Expanded(
            flex: flex[j],
            child: Padding(
              padding: EdgeInsets.only(right: 18 * s),
              child: RichDisplayText(
                j < values.length ? values[j] : '',
                style: style,
                textAlign: numericCol[j] ? TextAlign.right : TextAlign.left,
              ),
            ),
          ),
      ],
    );

    return Container(
      decoration: panelDecoration(s),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (columns.isNotEmpty)
            Container(
              padding: hPad.add(EdgeInsets.symmetric(vertical: 16 * s)),
              color: const Color(0x0DA78BFA),
              child: Row(
                children: [
                  if (ord > 0) SizedBox(width: badgeW),
                  Expanded(
                    child: cells([
                      for (final c in columns) c.toUpperCase(),
                    ], t.label),
                  ),
                ],
              ),
            ),
          for (var i = 0; i < rows.length; i++)
            Selectable(
              onTap: () => onTap(i),
              builder: (context, hover) => AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: hPad.add(EdgeInsets.symmetric(vertical: 14 * s)),
                decoration: BoxDecoration(
                  color: hover
                      ? const Color(0x1AA78BFA)
                      : (i.isOdd ? const Color(0x08FFFFFF) : null),
                  border: const Border(
                    top: BorderSide(color: DisplayColors.border, width: 0.6),
                  ),
                ),
                child: Row(
                  children: [
                    if (ord > 0)
                      SizedBox(
                        width: badgeW,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: OrdinalBadge(ord + i, filled: hover),
                        ),
                      ),
                    Expanded(child: cells(rows[i], t.cell)),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Stats, key-value, chips, buttons, progress.

Widget _stats(CatalogItemContext ctx, _Json data) {
  final List<_Json> items = [
    for (final it in _list(data['items']))
      if (it is Map) it.cast<String, Object?>(),
  ];
  if (items.isEmpty) return const SizedBox.shrink();
  return Builder(
    builder: (context) {
      final t = DisplayText.of(context);
      final double s = t.s;
      final bool anyDelta = items.any((it) => it['delta'] != null);
      final bool anySpark = items.any(
        (it) => numberList(it['spark']).length > 1,
      );
      return LayoutBuilder(
        builder: (context, c) {
          // Narrow screens (the phone) take smaller tiles, two per row.
          final bool narrow = c.maxWidth < 700 * s;
          final double gap = (narrow ? 14 : 22) * s;
          final double minTile = (narrow ? 130 : 250) * s;
          final int fit = ((c.maxWidth + gap) / (minTile + gap)).floor();
          final int cols = fit.clamp(1, items.length);
          final double w = (c.maxWidth - gap * (cols - 1)) / cols;
          Widget tile(_Json it) {
            final String value = _s(it['value']).trim();
            final List<double> spark = numberList(it['spark']);
            return Container(
              width: w,
              padding: EdgeInsets.all((narrow ? 18 : 26) * s),
              decoration: panelDecoration(s),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _s(it['label']).toUpperCase(),
                    style: t.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  SizedBox(height: 12 * s),
                  // Fixed height so long values that scale down do not
                  // make tiles of the same row uneven.
                  SizedBox(
                    height: t.statValue.fontSize! * 1.15,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        value.isEmpty ? '—' : value,
                        style: value.isEmpty
                            ? t.statValue.copyWith(
                                color: DisplayColors.textFaint,
                              )
                            : t.statValue,
                      ),
                    ),
                  ),
                  if (it['delta'] != null) ...[
                    SizedBox(height: 8 * s),
                    DisplayDelta(_s(it['delta'])),
                  ] else if (anyDelta) ...[
                    SizedBox(height: 8 * s),
                    Opacity(opacity: 0, child: DisplayDelta('+0')),
                  ],
                  if (spark.length > 1) ...[
                    SizedBox(height: 14 * s),
                    Sparkline(spark, height: 44 * s, delta: _s(it['delta'])),
                  ] else if (anySpark)
                    SizedBox(height: 58 * s),
                ],
              ),
            );
          }

          // Row by row, every tile as tall as the tallest of its row.
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < items.length; i += cols) ...[
                if (i > 0) SizedBox(height: gap),
                IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (
                        var j = i;
                        j < math.min(i + cols, items.length);
                        j++
                      ) ...[if (j > i) SizedBox(width: gap), tile(items[j])],
                    ],
                  ),
                ),
              ],
            ],
          );
        },
      );
    },
  );
}

List<_Json> _maps(Object? v) => [
  for (final it in _list(v))
    if (it is Map) it.cast<String, Object?>(),
];

Widget _steps(CatalogItemContext ctx, _Json data) {
  final List<_Json> items = _maps(data['items']);
  if (items.isEmpty) return const SizedBox.shrink();
  return DisplaySteps(items);
}

Widget _checklist(CatalogItemContext ctx, _Json data) {
  final List<_Json> items = _maps(data['items']);
  if (items.isEmpty) return const SizedBox.shrink();
  return DisplayChecklist(items);
}

Widget _callout(CatalogItemContext ctx, _Json data) {
  final String text = _s(data['text']);
  final String? title = data['title'] as String?;
  if (text.trim().isEmpty && title == null) return const SizedBox.shrink();
  return DisplayCallout(
    text: text,
    title: title,
    tone: data['tone'] as String? ?? 'info',
    by: data['by'] as String?,
  );
}

Widget _code(CatalogItemContext ctx, _Json data) {
  final String text = _s(data['text']);
  if (text.trim().isEmpty) return const SizedBox.shrink();
  return DisplayCode(text, lang: data['lang'] as String?);
}

Widget _chart(CatalogItemContext ctx, _Json data) => DisplayChart(
  kind: data['kind'] as String? ?? 'bar',
  labels: [for (final l in _list(data['labels'])) _s(l)],
  series: [
    for (final it in _maps(data['series']))
      if (numberList(it['values']) case final List<double> v when v.isNotEmpty)
        (name: it['name'] as String?, values: v),
  ],
  unit: data['unit'] as String?,
  height: (data['height'] as num?)?.toDouble(),
);

Widget _metric(CatalogItemContext ctx, _Json data) => DisplayMetric(
  label: _s(data['label']),
  value: _s(data['value']),
  delta: data['delta'] as String?,
  caption: data['caption'] as String?,
  spark: numberList(data['spark']),
);

Widget _keyValue(CatalogItemContext ctx, _Json data) {
  final List<List<String>> items = [
    for (final it in _list(data['items']))
      if (it is List && it.isNotEmpty)
        [_s(it[0]), it.length > 1 ? _s(it[1]) : ''],
  ];
  if (items.isEmpty) return const SizedBox.shrink();
  return Builder(
    builder: (context) {
      final t = DisplayText.of(context);
      final double s = t.s;
      final EdgeInsets cellPad = EdgeInsets.symmetric(vertical: 14 * s);
      return Container(
        decoration: panelDecoration(s),
        padding: EdgeInsets.symmetric(horizontal: 26 * s, vertical: 8 * s),
        // The key column takes its natural width (up to 45%), the value the rest.
        child: Table(
          columnWidths: const {
            0: MinColumnWidth(
              IntrinsicColumnWidth(),
              FractionColumnWidth(0.45),
            ),
            1: FlexColumnWidth(),
          },
          border: const TableBorder(
            horizontalInside: BorderSide(
              color: DisplayColors.border,
              width: 0.6,
            ),
          ),
          children: [
            for (final kv in items)
              TableRow(
                children: [
                  Padding(
                    padding: cellPad.copyWith(right: 24 * s),
                    child: Text(
                      kv[0],
                      style: t.bodyMuted.copyWith(fontSize: 20 * s),
                    ),
                  ),
                  Padding(
                    padding: cellPad,
                    child: RichDisplayText(
                      kv[1].trim().isEmpty ? '—' : kv[1],
                      style: t.cell,
                    ),
                  ),
                ],
              ),
          ],
        ),
      );
    },
  );
}

Widget _chips(CatalogItemContext ctx, _Json data) {
  final List<String> items = [
    for (final c in _list(data['items']))
      if (_s(c).trim().isNotEmpty) _s(c),
  ];
  final int ord = _ord(data);
  if (items.isEmpty) return const SizedBox.shrink();
  return Builder(
    builder: (context) {
      final t = DisplayText.of(context);
      final double s = t.s;
      return Wrap(
        spacing: 14 * s,
        runSpacing: 14 * s,
        children: [
          for (var i = 0; i < items.length; i++)
            Selectable(
              onTap: () => _dispatch(ctx, DisplayActions.tap, i),
              builder: (context, hover) => AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: EdgeInsets.fromLTRB(
                  ord > 0 ? 7 * s : 20 * s,
                  7 * s,
                  20 * s,
                  7 * s,
                ),
                decoration: BoxDecoration(
                  color: hover
                      ? const Color(0x26A78BFA)
                      : DisplayColors.surface,
                  borderRadius: BorderRadius.circular(40 * s),
                  border: Border.all(
                    color: hover
                        ? DisplayColors.borderStrong
                        : DisplayColors.border,
                    width: 1.2,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (ord > 0) ...[
                      OrdinalBadge(ord + i, filled: hover),
                      SizedBox(width: 12 * s),
                    ],
                    Flexible(
                      child: Text(
                        items[i],
                        style: t.body.copyWith(fontSize: 20 * s),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );
}

Widget _buttons(CatalogItemContext ctx, _Json data) {
  final List<String> items = [
    for (final c in _list(data['items']))
      if (_s(c).trim().isNotEmpty) _s(c),
  ];
  final int ord = _ord(data);
  if (items.isEmpty) return const SizedBox.shrink();
  return Builder(
    builder: (context) {
      final t = DisplayText.of(context);
      final double s = t.s;
      return Wrap(
        spacing: 18 * s,
        runSpacing: 14 * s,
        children: [
          for (var i = 0; i < items.length; i++)
            Selectable(
              onTap: () => _dispatch(ctx, DisplayActions.press, i),
              builder: (context, hover) {
                final bool primary = i == 0;
                final Color fg = primary
                    ? DisplayColors.background
                    : DisplayColors.accent;
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  padding: EdgeInsets.symmetric(
                    horizontal: 28 * s,
                    vertical: 16 * s,
                  ),
                  decoration: BoxDecoration(
                    color: primary
                        ? (hover
                              ? DisplayColors.accentSecondary
                              : DisplayColors.accent)
                        : (hover
                              ? const Color(0x26A78BFA)
                              : Colors.transparent),
                    borderRadius: BorderRadius.circular(14 * s),
                    border: Border.all(color: DisplayColors.accent, width: 1.4),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (ord > 0) ...[
                        Text(
                          '${ord + i}',
                          style: TextStyle(
                            fontSize: 16 * s,
                            fontWeight: FontWeight.w700,
                            color: fg.withValues(alpha: 0.65),
                          ),
                        ),
                        SizedBox(width: 12 * s),
                      ],
                      Flexible(
                        child: Text(
                          items[i],
                          style: TextStyle(
                            fontFamily: DisplayText.family,
                            fontSize: 21 * s,
                            fontWeight: FontWeight.w600,
                            color: fg,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      );
    },
  );
}

Widget _progress(CatalogItemContext ctx, _Json data) {
  final double? value = (data['value'] as num?)?.toDouble();
  final String? label = data['label'] as String?;
  return Builder(
    builder: (context) {
      final t = DisplayText.of(context);
      final double s = t.s;
      final double h = 12 * s;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(label ?? '', style: t.bodyMuted)),
              if (value != null)
                Text('${(value * 100).round()}%', style: t.value),
            ],
          ),
          SizedBox(height: 12 * s),
          ClipRRect(
            borderRadius: BorderRadius.circular(h),
            child: SizedBox(
              height: h,
              child: value == null
                  ? const LinearProgressIndicator(
                      backgroundColor: DisplayColors.surfaceHigh,
                      color: DisplayColors.accent,
                    )
                  : TweenAnimationBuilder<double>(
                      tween: Tween(end: value),
                      duration: const Duration(milliseconds: 500),
                      curve: Curves.easeOutCubic,
                      builder: (context, v, _) => Stack(
                        children: [
                          const Positioned.fill(
                            child: ColoredBox(color: DisplayColors.surfaceHigh),
                          ),
                          FractionallySizedBox(
                            widthFactor: v.clamp(0, 1),
                            child: Container(
                              decoration: const BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [
                                    DisplayColors.accentDim,
                                    DisplayColors.accent,
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        ],
      );
    },
  );
}

// ---------------------------------------------------------------------------
// Media.

Widget _image(CatalogItemContext ctx, _Json data) {
  final String? url = data['url'] as String?;
  final String? caption = data['caption'] as String?;
  final double? height = (data['height'] as num?)?.toDouble();
  return Builder(
    builder: (context) {
      final t = DisplayText.of(context);
      final double s = t.s;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: (height ?? 520) * s),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18 * s),
              child: url == null
                  ? SizedBox(height: 200 * s)
                  : displayImage(url, fit: BoxFit.contain),
            ),
          ),
          if (caption != null) ...[
            SizedBox(height: 10 * s),
            Text(caption, style: t.bodyMuted),
          ],
        ],
      );
    },
  );
}

Widget _video(CatalogItemContext ctx, _Json data) {
  final String? url = data['url'] as String?;
  if (url == null) return const SizedBox.shrink();
  return DisplayVideo(
    componentId: ctx.id,
    url: url,
    caption: data['caption'] as String?,
    loop: data['loop'] == true,
    full: data['full'] == true,
  );
}

Widget _html(CatalogItemContext ctx, _Json data) {
  final String? html = data['html'] as String?;
  if (html == null) return const SizedBox.shrink();
  return DisplayHtml(
    componentId: ctx.id,
    html: html,
    dataJson: data['dataJson'] as String?,
    height: (data['height'] as num?)?.toDouble(),
    fill: data['fill'] == true,
    onMessage: (text) => ctx.dispatchEvent(
      UserActionEvent(
        name: DisplayActions.message,
        sourceComponentId: ctx.id,
        context: {'text': text},
      ),
    ),
  );
}

Widget _graph(CatalogItemContext ctx, _Json data) => DisplayGraph(
  componentId: ctx.id,
  props: data,
  onNode: (node, step) => ctx.dispatchEvent(
    UserActionEvent(
      name: DisplayActions.node,
      sourceComponentId: ctx.id,
      context: {'node': node, 'step': step},
    ),
  ),
);

Widget _divider(CatalogItemContext ctx, _Json data) => Builder(
  builder: (context) => Container(
    height: 1,
    margin: EdgeInsets.symmetric(vertical: 6 * DisplayScale.of(context)),
    color: DisplayColors.border,
  ),
);

// ---------------------------------------------------------------------------
// Layouts.

List<String> _children(_Json data) => [
  for (final c in _list(data['children']))
    if (c is String) c,
];

Widget _column(CatalogItemContext ctx, _Json data) {
  final List<String> ids = _children(data);
  if (data['fill'] == true && ids.isNotEmpty) {
    return SizedBox.expand(child: ctx.buildChild(ids.first));
  }
  // Children that take the height left (graphs), when the column has a bounded one.
  final Set<String> grow = {
    for (final c in _list(data['grow']))
      if (c is String) c,
  };
  return LayoutBuilder(
    builder: (context, constraints) {
      final double gap = 30 * DisplayScale.of(context);
      if (grow.isNotEmpty && constraints.hasBoundedHeight) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < ids.length; i++) ...[
              if (i > 0) SizedBox(height: gap),
              if (grow.contains(ids[i]))
                Expanded(child: ctx.buildChild(ids[i]))
              else
                ctx.buildChild(ids[i]),
            ],
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < ids.length; i++) ...[
            if (i > 0) SizedBox(height: gap),
            ctx.buildChild(ids[i]),
          ],
        ],
      );
    },
  );
}

Widget _row(CatalogItemContext ctx, _Json data) {
  final List<String> ids = _children(data);
  final Set<String> grow = {
    for (final c in _list(data['grow']))
      if (c is String) c,
  };
  return LayoutBuilder(
    builder: (context, constraints) {
      final double s = DisplayScale.of(context);
      final double gap = 26 * s;
      // Children narrower than this (the phone) go one under the other.
      if (ids.length > 1 &&
          (constraints.maxWidth - gap * (ids.length - 1)) / ids.length <
              260 * s) {
        // In a bounded height the graphs share what the others leave.
        final bool bounded = grow.isNotEmpty && constraints.hasBoundedHeight;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
          children: [
            for (var i = 0; i < ids.length; i++) ...[
              if (i > 0) SizedBox(height: gap),
              if (bounded && grow.contains(ids[i]))
                Expanded(child: ctx.buildChild(ids[i]))
              else
                ctx.buildChild(ids[i]),
            ],
          ],
        );
      }
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < ids.length; i++) ...[
            if (i > 0) SizedBox(width: gap),
            Expanded(child: ctx.buildChild(ids[i])),
          ],
        ],
      );
    },
  );
}

Widget _grid(CatalogItemContext ctx, _Json data) {
  final List<String> ids = _children(data);
  final int wanted = ((data['cols'] as num?)?.toInt() ?? 2).clamp(1, 12);
  return LayoutBuilder(
    builder: (context, constraints) {
      final double s = DisplayScale.of(context);
      final double gap = 26 * s;
      // Fewer columns when the cells would get too narrow (the phone).
      final int fit = ((constraints.maxWidth + gap) / (140 * s + gap)).floor();
      final int cols = math.min(wanted, math.max(1, fit));
      final rows = <Widget>[];
      for (var start = 0; start < ids.length; start += cols) {
        if (rows.isNotEmpty) rows.add(SizedBox(height: gap));
        rows.add(
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var j = 0; j < cols; j++) ...[
                if (j > 0) SizedBox(width: gap),
                Expanded(
                  child: start + j < ids.length
                      ? ctx.buildChild(ids[start + j])
                      : const SizedBox.shrink(),
                ),
              ],
            ],
          ),
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: rows,
      );
    },
  );
}

// ---------------------------------------------------------------------------
// Form.

/// Data model path of a form's values.
String formPath(String formId) => '/forms/$formId';

Widget _form(CatalogItemContext ctx, _Json data) {
  return DisplayForm(
    formId: ctx.id,
    data: data,
    dataContext: ctx.dataContext,
    onSubmit: () => _dispatch(ctx, DisplayActions.submit),
    onCancel: () => _dispatch(ctx, DisplayActions.cancel),
  );
}
