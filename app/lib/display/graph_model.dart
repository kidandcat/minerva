/// The graph node's model: diagrams the brain describes as nodes and edges (and optional steps),
/// normalized here and drawn by the graph page (assets/graph/graph.js) with automatic layout.
///
/// The normalized graph is kept as JSON text in the node's `graph` prop (genui would read a
/// `{"path": ...}` object in a prop as a data binding), with the steps as given: [graphFrames]
/// expands them into complete frames for the page.
library;

import 'dart:convert';

import 'view_model.dart' show cellText, listOf, numOf, str;

/// Layouts: layered (dagre, a DAG by ranks), tree (Reingold-Tilford, else layered) and force.
const Set<String> graphLayouts = {'layered', 'tree', 'force'};

const Map<String, String> _layoutAliases = {
  'layered': 'layered',
  'dag': 'layered',
  'dagre': 'layered',
  'hierarchical': 'layered',
  'hierarchy': 'layered',
  'sugiyama': 'layered',
  'flow': 'layered',
  'tree': 'tree',
  'force': 'force',
  'network': 'force',
  'organic': 'force',
  'spring': 'force',
};

const Map<String, String> _dirAliases = {
  'tb': 'TB',
  'td': 'TB',
  'down': 'TB',
  'top-down': 'TB',
  'topdown': 'TB',
  'vertical': 'TB',
  'lr': 'LR',
  'right': 'LR',
  'left-right': 'LR',
  'horizontal': 'LR',
  'bt': 'BT',
  'up': 'BT',
  'rl': 'RL',
  'left': 'RL',
};

const Map<String, String> _shapeAliases = {
  'box': 'box',
  'rect': 'box',
  'rectangle': 'box',
  'square': 'box',
  'pill': 'pill',
  'round': 'pill',
  'rounded': 'pill',
  'stadium': 'pill',
  'circle': 'circle',
  'ellipse': 'circle',
  'oval': 'circle',
  'dot': 'circle',
  'diamond': 'diamond',
  'rhombus': 'diamond',
  'decision': 'diamond',
  'tri': 'tri',
  'triangle': 'tri',
  'agent': 'tri',
};

const Map<String, String> _sideAliases = {
  'top': 'top',
  'up': 'top',
  'n': 'top',
  'north': 'top',
  'bottom': 'bottom',
  'down': 'bottom',
  's': 'bottom',
  'south': 'bottom',
  'left': 'left',
  'w': 'left',
  'west': 'left',
  'right': 'right',
  'e': 'right',
  'east': 'right',
};

const Map<String, String> _arrowAliases = {
  'to': 'to',
  'end': 'to',
  'forward': 'to',
  '->': 'to',
  'true': 'to',
  'from': 'from',
  'start': 'from',
  'back': 'from',
  'backward': 'from',
  '<-': 'from',
  'both': 'both',
  'bi': 'both',
  '<->': 'both',
  'none': 'none',
  'no': 'none',
  '--': 'none',
  'false': 'none',
};

bool _flag(Map m, List<String> keys) => keys.any((k) => m[k] == true);

/// The graph props of a node from raw JSON: `{graph: <normalized JSON>, height?}`. A previous
/// `graph` (an update's `set` merged over the node's props) is the base the raw keys change.
Map<String, dynamic> normalizeGraph(Map raw) {
  final Object? prior = raw['graph'];
  // The graph given as an object of its own: its keys are the node's.
  if (prior is Map) return normalizeGraph({...raw, ...prior}..remove('graph'));
  Map<String, dynamic> base = {};
  if (prior is String) {
    try {
      final Object? d = jsonDecode(prior);
      if (d is Map<String, dynamic>) base = d;
    } catch (_) {}
  }
  final g = <String, dynamic>{...base};

  final String? layout = _layoutAliases[str(raw['layout'] ?? raw['algorithm'])?.toLowerCase().trim()];
  if (layout != null) g['layout'] = layout;
  g['layout'] ??= str(raw['type'])?.toLowerCase().trim() == 'tree' ? 'tree' : 'layered';
  final String? dir = _dirAliases[str(raw['dir'] ?? raw['direction'] ?? raw['rankdir'])?.toLowerCase().trim()];
  if (dir != null) g['dir'] = dir;
  g['dir'] ??= 'TB';
  if (raw['directed'] is bool) g['directed'] = raw['directed'];
  final String? caption = str(raw['caption']);
  if (caption != null) g['caption'] = caption;

  final bool newNodes = raw.containsKey('nodes');
  final bool newEdges = raw.containsKey('edges') || raw.containsKey('links');
  final bool newSteps = raw.containsKey('steps') || raw.containsKey('frames');
  // Node ids anywhere in the graph, to tell "a:p" (node a, port p) from a node called "a:p".
  final List<dynamic> rawNodes = newNodes ? listOf(raw['nodes']) : const [];
  final List<dynamic> rawSteps = newSteps ? listOf(raw['steps'] ?? raw['frames']) : const [];
  final ids = <String>{
    for (final Object? n in rawNodes) ?_nodeId(n),
    for (final Object? s in rawSteps)
      if (s is Map)
        for (final Object? n in listOf(s['nodes'])) ?_nodeId(n),
    if (!newNodes)
      for (final Object? n in listOf(base['nodes']))
        if (n is Map) '${n['id']}',
    if (!newSteps)
      for (final Object? s in listOf(base['steps']))
        if (s is Map)
          for (final Object? n in listOf(s['nodes']))
            if (n is Map) '${n['id']}',
  };
  if (newNodes) g['nodes'] = _nodes(rawNodes);
  if (newEdges) g['edges'] = _edges(raw['edges'] ?? raw['links'], ids);
  if (newSteps) {
    g['steps'] = [
      for (final Object? s in rawSteps) ?_step(s, ids),
    ];
  }
  g['nodes'] ??= [];
  g['edges'] ??= [];
  g['steps'] ??= [];

  final num? step = numOf(raw['step']);
  if (step != null) g['step'] = step.toInt().clamp(1, 1 << 20);

  final p = <String, dynamic>{'graph': jsonEncode(g)};
  final num? h = numOf(raw['height']);
  if (h != null) p['height'] = h.toDouble();
  return p;
}

String? _nodeId(Object? n) {
  if (n is String) return n;
  if (n is num) return cellText(n);
  if (n is! Map) return null;
  return str(n['id'] ?? n['name'] ?? n['key'] ?? n['label']);
}

List<Map<String, dynamic>> _nodes(List<dynamic> raw) {
  final out = <Map<String, dynamic>>[];
  for (final Object? n in raw) {
    final String? id = _nodeId(n);
    if (id == null || id.isEmpty) continue;
    if (n is! Map) {
      out.add({'id': id, 'label': id});
      continue;
    }
    final node = <String, dynamic>{
      'id': id,
      'label': str(n['label'] ?? n['text'] ?? n['title'] ?? n['name']) ?? id,
    };
    final String? sub = str(n['sub'] ?? n['subtitle'] ?? n['description'] ?? n['desc']);
    if (sub != null && sub.isNotEmpty) node['sub'] = sub;
    final String? color = str(n['color'] ?? n['colour']);
    if (color != null && color.isNotEmpty) node['color'] = color;
    final String? kind = str(n['kind'] ?? n['group'] ?? n['category'] ?? n['class']);
    if (kind != null && kind.isNotEmpty) node['kind'] = kind;
    final String? shape = _shapeAliases[str(n['shape'])?.toLowerCase().trim()];
    if (shape != null) node['shape'] = shape;
    final ports = <Map<String, dynamic>>[];
    for (final Object? p in listOf(n['ports'])) {
      if (p is String || p is num) {
        final String pid = cellText(p);
        if (pid.isNotEmpty) ports.add({'id': pid, 'label': pid});
      } else if (p is Map) {
        final String? pid = str(p['id'] ?? p['name'] ?? p['label']);
        if (pid == null || pid.isEmpty) continue;
        final String label = str(p['label']) ?? pid;
        final String? side = _sideAliases[str(p['side'])?.toLowerCase().trim()];
        ports.add({'id': pid, if (label.isNotEmpty) 'label': label, 'side': ?side});
      }
    }
    if (ports.isNotEmpty) node['ports'] = ports;
    if (_flag(n, ['hl', 'highlight', 'highlighted'])) node['hl'] = true;
    out.add(node);
  }
  return out;
}

/// "a:p" is port p of node a when there is no node called "a:p" but there is an a.
(String, String?) _end(String raw, Set<String> ids) {
  if (ids.contains(raw)) return (raw, null);
  final int i = raw.lastIndexOf(':');
  if (i > 0 && i < raw.length - 1 && ids.contains(raw.substring(0, i))) {
    return (raw.substring(0, i), raw.substring(i + 1));
  }
  return (raw, null);
}

List<Map<String, dynamic>> _edges(Object? raw, Set<String> ids) {
  final out = <Map<String, dynamic>>[];
  for (final Object? e in listOf(raw)) {
    Map m;
    if (e is List && e.length >= 2) {
      m = {'from': e[0], 'to': e[1], if (e.length > 2) 'label': e[2]};
    } else if (e is Map) {
      m = e;
    } else {
      continue;
    }
    final String? from = str(m['from'] ?? m['source'] ?? m['src'] ?? m['a']);
    final String? to = str(m['to'] ?? m['target'] ?? m['dst'] ?? m['b']);
    if (from == null || to == null || from.isEmpty || to.isEmpty) continue;
    final (String a, String? ap) = _end(from, ids);
    final (String b, String? bp) = _end(to, ids);
    final edge = <String, dynamic>{'from': a, 'to': b};
    final String? fp = str(m['fromPort'] ?? m['sourcePort']) ?? ap;
    final String? tp = str(m['toPort'] ?? m['targetPort']) ?? bp;
    if (fp != null && fp.isNotEmpty) edge['fp'] = fp;
    if (tp != null && tp.isNotEmpty) edge['tp'] = tp;
    final String? id = str(m['id']);
    if (id != null && id.isNotEmpty) edge['id'] = id;
    final String? label = str(m['label'] ?? m['text']);
    if (label != null && label.isNotEmpty) edge['label'] = label;
    final String? arrow = m['directed'] == false
        ? 'none'
        : _arrowAliases[str(m['arrow'] ?? m['arrows'] ?? m['dir'])?.toLowerCase().trim()];
    if (arrow != null) edge['arrow'] = arrow;
    if (_flag(m, ['hl', 'highlight', 'highlighted'])) edge['hl'] = true;
    if (_flag(m, ['dash', 'dashed']) || str(m['style']) == 'dashed') edge['dash'] = true;
    out.add(edge);
  }
  return out;
}

Map<String, dynamic>? _step(Object? s, Set<String> ids) {
  if (s is String) return {'caption': s};
  if (s is! Map) return null;
  final step = <String, dynamic>{};
  final String? caption = str(s['caption'] ?? s['text'] ?? s['title'] ?? s['label']);
  if (caption != null) step['caption'] = caption;
  if (s.containsKey('nodes')) step['nodes'] = _nodes(listOf(s['nodes']));
  if (s.containsKey('edges') || s.containsKey('links')) step['edges'] = _edges(s['edges'] ?? s['links'], ids);
  final Object? hl = s['hl'] ?? s['highlight'];
  final List<String> marked = hl is List ? [for (final Object? h in hl) ?str(h)] : [?str(hl)];
  if (marked.isNotEmpty) step['hl'] = marked;
  return step;
}

/// The graph of a node's props (its `graph` JSON), or an empty one.
Map<String, dynamic> graphOf(Map props) {
  final Object? g = props['graph'];
  if (g is String) {
    try {
      final Object? d = jsonDecode(g);
      if (d is Map<String, dynamic>) return d;
    } catch (_) {}
  }
  return {'nodes': [], 'edges': [], 'steps': []};
}

/// The frames the page shows, each a complete graph: a step without nodes or edges keeps the
/// previous step's (the first one, the graph's own).
List<Map<String, dynamic>> graphFrames(Map<String, dynamic> g) {
  List<dynamic> nodes = listOf(g['nodes']);
  List<dynamic> edges = listOf(g['edges']);
  final List<dynamic> steps = listOf(g['steps']);
  if (steps.isEmpty) {
    return [
      {'caption': ?g['caption'], 'nodes': nodes, 'edges': edges},
    ];
  }
  return [
    for (final Object? s in steps)
      if (s is Map) ...[
        {
          'caption': ?s['caption'],
          'nodes': nodes = s.containsKey('nodes') ? listOf(s['nodes']) : nodes,
          'edges': edges = s.containsKey('edges') ? listOf(s['edges']) : edges,
          'hl': ?s['hl'],
        },
      ],
  ];
}

/// What the graph page gets as `minerva.data`.
String graphPageData(Map props) {
  final Map<String, dynamic> g = graphOf(props);
  return jsonEncode({
    'layout': g['layout'] ?? 'layered',
    'dir': g['dir'] ?? 'TB',
    'directed': g['directed'] ?? true,
    'step': ?g['step'],
    'frames': graphFrames(g),
  });
}

/// Mistakes in a graph the brain should hear about: edges to nodes that do not exist and ports
/// that are not declared.
List<String> graphWarnings(String nodeId, Map props) {
  final List<Map<String, dynamic>> frames = graphFrames(graphOf(props));
  final out = <String>{};
  for (var i = 0; i < frames.length; i++) {
    final Map<String, Map> byId = {
      for (final Object? n in listOf(frames[i]['nodes']))
        if (n is Map) '${n['id']}': n,
    };
    final String where = frames.length > 1 ? ' (step ${i + 1})' : '';
    if (byId.isEmpty) out.add('graph $nodeId has no nodes$where');
    for (final Object? e in listOf(frames[i]['edges'])) {
      if (e is! Map) continue;
      for (final (String end, String portKey) in [('from', 'fp'), ('to', 'tp')]) {
        final Map? n = byId['${e[end]}'];
        if (n == null) {
          out.add('graph $nodeId: edge ${e['from']}->${e['to']} names no node "${e[end]}"$where');
        } else if (e[portKey] != null &&
            !listOf(n['ports']).any((p) => p is Map && p['id'] == e[portKey])) {
          out.add('graph $nodeId: node ${e[end]} has no port "${e[portKey]}"$where');
        }
      }
    }
  }
  return out.take(6).toList();
}
