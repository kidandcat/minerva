/// The graph node on screen: a page of its own ([DisplayHtml]) running assets/graph/graph.js,
/// which lays the graph out (dagre, d3-hierarchy, d3-force; bundled, never from a CDN), fits it
/// to the room it gets and animates its steps.
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'graph_model.dart';
import 'html_widgets.dart';
import 'theme.dart';

/// The layout libraries, in load order (d3-force needs dispatch, quadtree and timer).
const List<String> _vendor = [
  'd3-dispatch.min.js',
  'd3-quadtree.min.js',
  'd3-timer.min.js',
  'd3-force.min.js',
  'd3-hierarchy.min.js',
  'dagre.min.js',
];

Future<String>? _page;

/// The graph page (the same for every graph: the graph itself goes in as `minerva.data`).
Future<String> graphPage([AssetBundle? bundle]) => _page ??= _buildPage(bundle ?? rootBundle);

Future<String> _buildPage(AssetBundle bundle) async {
  Future<String> asset(String path) => bundle.loadString(path, cache: false);
  // Inside a <script>: "</script" would end it.
  String script(String js) => '<script>${js.replaceAll('</script', r'<\/script')}</script>';
  final buf = StringBuffer()
    ..write('<style>${await asset('assets/graph/graph.css')}</style><div id="graph"></div>');
  for (final String v in _vendor) {
    buf.write(script(await asset('assets/graph/vendor/$v')));
  }
  buf.write(script(await asset('assets/graph/graph.js')));
  return buf.toString();
}

/// A graph: the whole height it is given when bounded (a view of its own), else [height].
class DisplayGraph extends StatelessWidget {
  const DisplayGraph({
    super.key,
    required this.componentId,
    required this.props,
    required this.onNode,
  });

  final String componentId;

  /// The node's props (`graph`, `height`).
  final Map<String, Object?> props;

  /// A node tapped: its id and the step on screen (1-based).
  final void Function(String node, int step) onNode;

  @override
  Widget build(BuildContext context) {
    final double s = DisplayScale.of(context);
    final double? height = (props['height'] as num?)?.toDouble();
    final String data = graphPageData(props);
    return LayoutBuilder(
      builder: (context, constraints) {
        final bool fill = height == null && constraints.hasBoundedHeight;
        final Widget page = FutureBuilder<String>(
          future: graphPage(),
          builder: (context, snap) {
            final String? html = snap.data;
            if (html == null) return const SizedBox.shrink();
            return DisplayHtml(
              componentId: componentId,
              html: html,
              dataJson: data,
              fill: true,
              onMessage: (text) {
                try {
                  final Object? m = jsonDecode(text);
                  if (m is Map && m['node'] != null) {
                    onNode('${m['node']}', (m['step'] as num? ?? 1).toInt());
                  }
                } catch (_) {}
              },
            );
          },
        );
        if (fill) return SizedBox.expand(child: page);
        return SizedBox(height: (height ?? 520) * s, child: page);
      },
    );
  }
}
