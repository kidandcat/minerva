import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/display/graph_model.dart';
import 'package:minerva/display/html_widgets.dart';
import 'package:minerva/display/theme.dart' show HtmlStatus;
import 'package:minerva/display/view_model.dart';

void main() {
  group('normalizeGraph', () {
    test('reads aliases, string nodes, list edges and "node:port" ends', () {
      final g = graphOf(normalizeGraph({
        'layout': 'dag',
        'dir': 'horizontal',
        'nodes': [
          'a',
          {'name': 'b', 'text': 'Bee', 'description': 'sub', 'group': 'k', 'shape': 'rhombus', 'highlight': true},
          {'id': 'c', 'ports': ['in', {'name': 'out', 'side': 'e'}]},
        ],
        'links': [
          ['a', 'b', 'go'],
          {'source': 'b', 'target': 'c:in', 'dashed': true, 'arrows': 'both'},
          {'from': 'c:out', 'to': 'a', 'directed': false, 'hl': true},
        ],
        'height': 300,
      }));
      expect(g['layout'], 'layered');
      expect(g['dir'], 'LR');
      expect(g['nodes'][0], {'id': 'a', 'label': 'a'});
      expect(g['nodes'][1], {'id': 'b', 'label': 'Bee', 'sub': 'sub', 'kind': 'k', 'shape': 'diamond', 'hl': true});
      expect(g['nodes'][2]['ports'], [
        {'id': 'in', 'label': 'in'},
        {'id': 'out', 'label': 'out', 'side': 'right'},
      ]);
      expect(g['edges'], [
        {'from': 'a', 'to': 'b', 'label': 'go'},
        {'from': 'b', 'to': 'c', 'tp': 'in', 'arrow': 'both', 'dash': true},
        {'from': 'c', 'to': 'a', 'fp': 'out', 'arrow': 'none', 'hl': true},
      ]);
      expect(normalizeGraph({'nodes': ['a'], 'height': 300})['height'], 300.0);
    });

    test('a node whose id has a colon is not split into a port', () {
      final g = graphOf(normalizeGraph({
        'nodes': ['x:1', 'y'],
        'edges': [['x:1', 'y']],
      }));
      expect(g['edges'], [
        {'from': 'x:1', 'to': 'y'},
      ]);
    });

    test('defaults: layered TB, tree when the node type is tree', () {
      final g = graphOf(normalizeGraph({'nodes': ['a']}));
      expect([g['layout'], g['dir']], ['layered', 'TB']);
      expect(graphOf(normalizeGraph({'type': 'tree', 'nodes': ['a']}))['layout'], 'tree');
      expect(graphOf(normalizeGraph({'layout': 'network', 'nodes': ['a']}))['layout'], 'force');
    });

    test('an update merges over the previous graph', () {
      final first = normalizeGraph({
        'layout': 'tree',
        'nodes': ['a', 'b'],
        'edges': [['a', 'b']],
      });
      final g = graphOf(normalizeGraph({...first, 'nodes': ['a', 'b', 'c'], 'step': 0}));
      expect(g['layout'], 'tree');
      expect((g['nodes'] as List).length, 3);
      expect((g['edges'] as List).length, 1);
      expect(g['step'], 1);
    });

    test('steps carry nodes and edges over from the previous one', () {
      final props = normalizeGraph({
        'nodes': ['a', 'b'],
        'edges': [['a', 'b']],
        'steps': [
          'start',
          {'caption': 'add c', 'nodes': ['a', 'b', 'c'], 'hl': 'c'},
          {'text': 'link', 'edges': [['b', 'c']]},
        ],
      });
      final frames = graphFrames(graphOf(props));
      expect(frames.map((f) => f['caption']), ['start', 'add c', 'link']);
      expect(frames.map((f) => (f['nodes'] as List).length), [2, 3, 3]);
      expect(frames.map((f) => (f['edges'] as List).length), [1, 1, 1]);
      expect(frames[2]['edges'], [
        {'from': 'b', 'to': 'c'},
      ]);
      expect(frames[1]['hl'], ['c']);
      final data = jsonDecode(graphPageData(props)) as Map;
      expect(data['layout'], 'layered');
      expect(data['directed'], true);
      expect((data['frames'] as List).length, 3);
    });

    test('warns about edges to missing nodes, undeclared ports and empty graphs', () {
      final w = graphWarnings(
        'g1',
        normalizeGraph({
          'nodes': [
            'a',
            {'id': 'b', 'ports': ['p']},
          ],
          'edges': [
            ['a', 'zz'],
            {'from': 'a', 'to': 'b', 'toPort': 'q'},
            ['a', 'b:p'],
          ],
        }),
      );
      expect(w, [
        'graph g1: edge a->zz names no node "zz"',
        'graph g1: node b has no port "q"',
      ]);
      expect(graphWarnings('g2', normalizeGraph({'nodes': []})), ['graph g2 has no nodes']);
    });
  });

  group('markGrow', () {
    test('marks graphs without a height and the rows holding one', () {
      final DisplayNode root = DisplayNode(id: 'root', type: 'column', props: {}, children: [
        DisplayNode(id: 'h', type: 'heading', props: {}),
        DisplayNode(id: 'g1', type: 'graph', props: {}),
        DisplayNode(id: 'g2', type: 'graph', props: {'height': 200}),
        DisplayNode(id: 'r', type: 'row', props: {}, children: [
          DisplayNode(id: 't', type: 'text', props: {}),
          DisplayNode(id: 'g3', type: 'graph', props: {}),
        ]),
      ]);
      expect(markGrow(root), isTrue);
      expect(root.props['grow'], ['g1', 'r']);
      expect(root.children.last.props['grow'], ['g3']);

      root.children.removeWhere((n) => n.id != 'g2');
      expect(markGrow(root), isFalse);
      expect(root.props.containsKey('grow'), isFalse);
    });
  });

  group('graph tool', () {
    test('shows a graph, reports it and forwards node taps', () async {
      final c = DisplayController();
      addTearDown(c.dispose);
      final events = <String>[];
      final sub = c.userEvents.listen(events.add);
      addTearDown(sub.cancel);

      expect(c.callTool('graph', {'title': 'x'}), startsWith('error:'));
      final r = c.callTool('graph', {
        'title': '2+1',
        'id': 'net',
        'nodes': [
          'a',
          {'id': 'b', 'label': 'Bee'},
        ],
        'edges': [['a', 'b'], ['a', 'nope']],
        'steps': ['one', 'two'],
      });
      expect(r, contains('names no node "nope"'));
      expect(c.current!.fills, isTrue);
      final DisplayNode g = c.current!.root.children.single;
      expect([g.id, g.type], ['net', 'graph']);
      expect(c.getState(), contains('graph net: 2 nodes, 2 edges, layered TB; step 1/2; "one"; not rendered yet'));

      final st = HtmlStatus(html: '')
        ..loaded = true
        ..state = '{"step":2,"of":2}';
      c.reportHtml('net', st);
      final line = await c.settleHtml(timeout: const Duration(milliseconds: 100));
      expect(line, 'graph net: 2 nodes, 2 edges, layered TB; step 2/2; "two"');

      c.handleAction(c.current!.surfaceId, 'net', 'node', {'node': 'b', 'step': 2});
      c.handleAction(c.current!.surfaceId, 'net', 'node', {'node': 'ghost', 'step': 1});
      await Future<void>.delayed(Duration.zero);
      expect(events.single, contains('tapped node "Bee" (b) in graph net, step 2/2 in "2+1"'));

      expect(c.callTool('update', {'id': 'net', 'set': {'step': 1}}), startsWith('ok'));
      expect(graphOf(c.current!.root.children.single.props)['step'], 1);
      expect((graphOf(c.current!.root.children.single.props)['nodes'] as List).length, 2);
    });

    test('is a show node too, with its height', () {
      final c = DisplayController();
      addTearDown(c.dispose);
      c.callTool('show', {
        'title': 'Panel',
        'body': [
          {'type': 'diagram', 'nodes': ['a'], 'height': 240},
        ],
      });
      final DisplayNode g = c.current!.root.children.single;
      expect(g.type, 'graph');
      expect(g.props['height'], 240.0);
      expect(c.current!.fills, isFalse);
    });
  });

  group('html page policy', () {
    test('allows inline styles and reports blocked content with detail', () {
      final doc = htmlDocument('<p style="display:flex">x</p>', scale: 1);
      expect(doc, contains("style-src 'self' 'unsafe-inline'"));
      expect(doc, contains('securitypolicyviolation'));
      expect(doc, contains('failed to load'));
    });
  });
}
