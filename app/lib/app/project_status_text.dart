import 'package:flutter/material.dart';

import '../display/theme.dart';

/// A parsed piece of a project card's status line: either a text run (with an optional color)
/// or an inline Material icon shortcode.
sealed class StatusSegment {
  const StatusSegment();
}

/// Plain or colored text inside a project status.
final class StatusTextSegment extends StatusSegment {
  const StatusTextSegment(this.text, {this.color});

  final String text;
  final Color? color;
}

/// An inline Material icon resolved from a `:name:` shortcode.
final class StatusIconSegment extends StatusSegment {
  const StatusIconSegment(this.name, this.icon, {this.color});

  final String name;
  final IconData icon;
  final Color? color;
}

/// Lightweight inline markup for project card statuses:
/// - Native Unicode emojis pass through verbatim.
/// - Vector Material icons via `:name:` shortcodes (`:users:`, `:people:`, `:sales:`, `:euro:`,
///   `:up:`, `:down:`, `:live:`, `:check:`, `:warn:`, `:star:`, `:rocket:`).
/// - Inline theme colors via `[color]...[/color]` (`green`, `red`, `amber`, `blue`, `accent`,
///   `muted`, plus semantic aliases `positive`, `negative`, `warn`, `yellow`, `info`, `purple`,
///   `faint`).
///
/// Unrecognized tags, unclosed tags, or unknown `:tokens:` are kept verbatim as plain text so
/// plain status lines render identically to regular text.
abstract final class ProjectStatusMarkup {
  static const Color amber = Color(0xFFFBBF24);
  static const Color blue = Color(0xFF7DD3FC);

  /// Supported inline Material icons and their default semantic tint (null inherits text color).
  static const Map<String, ({IconData icon, Color? color})> icons = {
    'users': (icon: Icons.people_outline, color: null),
    'people': (icon: Icons.people_outline, color: null),
    'sales': (icon: Icons.payments_outlined, color: null),
    'euro': (icon: Icons.payments_outlined, color: null),
    'up': (icon: Icons.trending_up, color: DisplayColors.positive),
    'down': (icon: Icons.trending_down, color: DisplayColors.negative),
    'live': (icon: Icons.check_circle_outline, color: DisplayColors.positive),
    'check': (icon: Icons.check_circle_outline, color: DisplayColors.positive),
    'warn': (icon: Icons.warning_amber_rounded, color: amber),
    'star': (icon: Icons.star_outline, color: amber),
    'rocket': (icon: Icons.rocket_launch_outlined, color: DisplayColors.accent),
  };

  /// Supported `[color]...[/color]` names mapped to Minerva's theme palette.
  static const Map<String, Color> colors = {
    'green': DisplayColors.positive,
    'positive': DisplayColors.positive,
    'red': DisplayColors.negative,
    'negative': DisplayColors.negative,
    'amber': amber,
    'yellow': amber,
    'warn': amber,
    'blue': blue,
    'info': blue,
    'accent': DisplayColors.accent,
    'purple': DisplayColors.accent,
    'muted': DisplayColors.textMuted,
    'faint': DisplayColors.textFaint,
  };

  static final RegExp _colorTag = RegExp(
    '\\[(${colors.keys.join('|')})\\](.*?)\\[/\\1\\]',
    caseSensitive: false,
    dotAll: true,
  );

  static final RegExp _iconToken = RegExp(
    ':(${icons.keys.join('|')}):',
    caseSensitive: false,
  );

  /// Whether [text] contains any valid inline color tag or icon shortcode.
  static bool hasMarkup(String text) => _colorTag.hasMatch(text) || _iconToken.hasMatch(text);

  /// Parses [text] into a flat list of [StatusSegment]s.
  static List<StatusSegment> parse(String text) {
    if (text.isEmpty) return const [];
    final out = <StatusSegment>[];
    var cursor = 0;

    void parseChunk(String chunk, Color? overrideColor) {
      if (chunk.isEmpty) return;
      var pos = 0;
      for (final m in _iconToken.allMatches(chunk)) {
        if (m.start > pos) {
          out.add(StatusTextSegment(chunk.substring(pos, m.start), color: overrideColor));
        }
        final key = m.group(1)!.toLowerCase();
        final spec = icons[key]!;
        out.add(StatusIconSegment(key, spec.icon, color: overrideColor ?? spec.color));
        pos = m.end;
      }
      if (pos < chunk.length) {
        out.add(StatusTextSegment(chunk.substring(pos), color: overrideColor));
      }
    }

    for (final m in _colorTag.allMatches(text)) {
      if (m.start > cursor) {
        parseChunk(text.substring(cursor, m.start), null);
      }
      final color = colors[m.group(1)!.toLowerCase()];
      parseChunk(m.group(2)!, color);
      cursor = m.end;
    }
    if (cursor < text.length) {
      parseChunk(text.substring(cursor), null);
    }
    return out;
  }

  /// Strips markup tags and icon shortcodes from [text], collapsing extra spaces.
  static String plainText(String text) {
    if (!hasMarkup(text)) return text;
    final buf = StringBuffer();
    for (final seg in parse(text)) {
      if (seg is StatusTextSegment) buf.write(seg.text);
    }
    return buf.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Builds [InlineSpan]s and matching [PlaceholderDimensions] for [text] at [baseStyle].
  static ({List<InlineSpan> spans, List<PlaceholderDimensions> placeholders}) buildSpans(
    String text,
    TextStyle? baseStyle, {
    required TextScaler textScaler,
  }) {
    final segments = parse(text);
    final fontSize = baseStyle?.fontSize ?? 12.0;
    // Keep icon height <= line height (1.3x) even under text scaling so card extent stays exact.
    final iconSize = fontSize * 1.05;
    final scaledIcon = textScaler.scale(iconSize);
    final spans = <InlineSpan>[];
    final placeholders = <PlaceholderDimensions>[];

    for (final seg in segments) {
      switch (seg) {
        case StatusTextSegment(:final text, :final color):
          spans.add(TextSpan(
            text: text,
            style: color == null ? null : TextStyle(color: color),
          ));
        case StatusIconSegment(:final name, :final icon, :final color):
          final iconColor = color ?? baseStyle?.color;
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.only(right: 1),
              child: Icon(
                icon,
                size: iconSize,
                applyTextScaling: true,
                color: iconColor,
                semanticLabel: name,
              ),
            ),
          ));
          placeholders.add(PlaceholderDimensions(
            size: Size(scaledIcon + 1, scaledIcon),
            alignment: PlaceholderAlignment.middle,
          ));
      }
    }

    return (spans: spans, placeholders: placeholders);
  }

  /// Whether [text] overflows [maxLines] within [maxWidth] at [style] and [textScaler].
  static bool exceedsMaxLines(
    String text, {
    required TextStyle? style,
    required int maxLines,
    required double maxWidth,
    required TextDirection textDirection,
    required TextScaler textScaler,
  }) {
    if (text.isEmpty || !maxWidth.isFinite || maxWidth <= 0) return false;
    final TextSpan root;
    List<PlaceholderDimensions> placeholders = const [];
    if (hasMarkup(text)) {
      final built = buildSpans(text, style, textScaler: textScaler);
      root = TextSpan(style: style, children: built.spans);
      placeholders = built.placeholders;
    } else {
      root = TextSpan(text: text, style: style);
    }
    final painter = TextPainter(
      text: root,
      maxLines: maxLines,
      textDirection: textDirection,
      textScaler: textScaler,
    );
    if (placeholders.isNotEmpty) {
      painter.setPlaceholderDimensions(placeholders);
    }
    painter.layout(maxWidth: maxWidth);
    final exceeded = painter.didExceedMaxLines;
    painter.dispose();
    return exceeded;
  }
}

/// Renders a project card's status text with optional inline icons and theme colors.
///
/// Plain strings without markup render as a normal [Text] widget (100% backwards-compatible).
class ProjectStatusText extends StatelessWidget {
  const ProjectStatusText(
    this.text, {
    super.key,
    this.style,
    this.maxLines,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;

  @override
  Widget build(BuildContext context) {
    final overflow = maxLines == null ? null : TextOverflow.ellipsis;
    if (!ProjectStatusMarkup.hasMarkup(text)) {
      return Text(
        text,
        style: style,
        maxLines: maxLines,
        overflow: overflow,
      );
    }
    final resolved = DefaultTextStyle.of(context).style.merge(style);
    final built = ProjectStatusMarkup.buildSpans(
      text,
      resolved,
      textScaler: MediaQuery.textScalerOf(context),
    );
    return Text.rich(
      TextSpan(style: style, children: built.spans),
      maxLines: maxLines,
      overflow: overflow,
    );
  }
}
