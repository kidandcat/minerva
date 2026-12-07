import 'package:minerva/display/view_model.dart';
import 'package:flutter_test/flutter_test.dart';

import 'display_controller_test.dart' show pumpDisplay, tearDownDisplay, settle;

Map<String, dynamic> _props(Map raw) {
  final DisplayNode? n = NodeParser().parseNode(raw);
  expect(n, isNotNull, reason: 'parses ${raw['type']}');
  return n!.props;
}

const Map<String, dynamic> richView = {
  'title': 'Nodos nuevos',
  'body': [
    {
      'type': 'metric',
      'label': 'Ingresos',
      'value': '48.230 €',
      'delta': '+12%',
      'spark': [3, 4, 4, 6, 5, 8],
    },
    {
      'type': 'stats',
      'items': [
        {
          'label': 'Usuarios',
          'value': 12480,
          'delta': '+3%',
          'spark': '1 2 3 5',
        },
        {'label': 'Pedidos', 'value': ''},
      ],
    },
    {
      'type': 'row',
      'children': [
        {
          'type': 'chart',
          'labels': ['Q1', 'Q2', 'Q3'],
          'series': [
            {
              'name': '2025',
              'values': [4, 5, -2],
            },
            {
              'name': '2026',
              'values': [5, 6, 7],
            },
          ],
        },
        {
          'type': 'line',
          'values': [20, 22, 21, 25, 30],
          'unit': '°C',
        },
      ],
    },
    {
      'type': 'timeline',
      'items': [
        {'title': 'Pedido recibido', 'state': 'done', 'time': '9:02'},
        {'title': 'Preparando', 'text': 'En el almacén', 'state': 'current'},
        {'title': 'Entregado'},
      ],
    },
    {
      'type': 'todo',
      'items': [
        '[x] Pan',
        '[ ] Leche',
        {'text': 'Huevos', 'checked': true},
      ],
    },
    {'type': 'warning', 'title': 'Batería baja', 'text': 'Quedan 8 minutos.'},
    {
      'type': 'quote',
      'text': 'La imaginación es más importante.',
      'by': 'Einstein',
    },
    {
      'type': 'pre',
      'lang': 'sh',
      'text': 'curl -s https://example.com | jq .\necho ok',
    },
  ],
};

void main() {
  group('normalization of the new node types', () {
    test('aliases map to the new types', () {
      for (final MapEntry<String, String> e in {
        'timeline': 'steps',
        'stepper': 'steps',
        'todo': 'checklist',
        'tasks': 'checklist',
        'quote': 'callout',
        'warning': 'callout',
        'note': 'callout',
        'pre': 'code',
        'snippet': 'code',
        'bar': 'chart',
        'linechart': 'chart',
        'plot': 'chart',
        'kpi': 'metric',
        'sparkline': 'metric',
      }.entries) {
        expect(NodeParser.normalizeType(e.key), e.value, reason: e.key);
      }
    });

    test('steps normalize states', () {
      final List<dynamic> items = _props({
        'type': 'steps',
        'items': [
          {'title': 'a', 'state': 'completed'},
          {'title': 'b', 'state': 'current'},
          {'title': 'c', 'state': 'failed'},
          {'title': 'd', 'state': 'pending'},
          {'title': 'e', 'done': true},
          'f',
        ],
      })['items'];
      expect(items.map((s) => s['state']).toList(), [
        'done',
        'now',
        'error',
        'todo',
        'done',
        null,
      ]);
      expect(items.last['title'], 'f');
    });

    test('checklist reads [x] strings, ticks and maps', () {
      final List<dynamic> items = _props({
        'type': 'checklist',
        'items': [
          '[x] Pan',
          '[ ] Leche',
          '✓ Agua',
          {'text': 'Huevos', 'checked': true},
          'Sal',
        ],
      })['items'];
      expect(items.map((c) => c['text']).toList(), [
        'Pan',
        'Leche',
        'Agua',
        'Huevos',
        'Sal',
      ]);
      expect(items.map((c) => c['done'] == true).toList(), [
        true,
        false,
        true,
        true,
        false,
      ]);
    });

    test('callout takes its tone from the type', () {
      expect(_props({'type': 'warning', 'text': 'x'})['tone'], 'warn');
      expect(_props({'type': 'quote', 'text': 'x'})['tone'], 'quote');
      expect(
        _props({'type': 'callout', 'text': 'x', 'tone': 'error'})['tone'],
        'error',
      );
      expect(_props({'type': 'note', 'text': 'x'})['tone'], 'info');
    });

    test('chart reads values in several shapes', () {
      final Map<String, dynamic> map = _props({
        'type': 'bar',
        'values': {'ene': 3, 'feb': 5},
      });
      expect(map['kind'], 'bar');
      expect(map['labels'], ['ene', 'feb']);
      expect(map['series'][0]['values'], [3, 5]);

      final Map<String, dynamic> pairs = _props({
        'type': 'chart',
        'values': [
          ['a', 1],
          ['b', 2.5],
        ],
      });
      expect(pairs['labels'], ['a', 'b']);
      expect(pairs['series'][0]['values'], [1, 2.5]);

      final Map<String, dynamic> line = _props({
        'type': 'line',
        'values': '1, 2, 3',
      });
      expect(line['kind'], 'line');
      expect(line['series'][0]['values'], [1, 2, 3]);
    });

    test('normalizing twice changes nothing (update set/append re-run it)', () {
      for (final Object? raw in richView['body'] as List) {
        final Map<String, dynamic> once = _props(raw as Map);
        final Map<String, dynamic> twice = NodeParser.normalizeProps(
          NodeParser.normalizeType(raw['type'])!,
          {'type': raw['type'], ...once},
        );
        expect(twice, once, reason: '${raw['type']}');
      }
    });
  });

  testWidgets('the new node types render and describe themselves', (
    tester,
  ) async {
    final c = await pumpDisplay(tester);
    expect(c.callTool('show', richView), startsWith('ok:'));
    await settle(tester);

    expect(find.text('Pedido recibido'), findsOneWidget);
    expect(find.text('Batería baja'), findsOneWidget);
    expect(find.text('2025'), findsOneWidget);

    final String state = c.getState();
    expect(
      state,
      contains('metric metric1: Ingresos=48.230 € (+12%), sparkline of 6'),
    );
    expect(
      state,
      contains('chart chart1 bar: 3 labels, 2025 3 values, 2026 3 values'),
    );
    expect(state, contains('chart chart2 line'));
    expect(state, contains('done "Pedido recibido" (9:02)'));
    expect(state, contains('now "Preparando"'));
    expect(state, contains('[x] "Pan"'));
    expect(state, contains('[ ] "Leche"'));
    expect(state, contains('callout callout1 warn "Batería baja"'));
    expect(state, contains('callout callout2 quote'));
    expect(state, contains('code code1 sh: 2 lines'));

    expect(c.rendererErrors, isEmpty);
    expect(tester.takeException(), isNull);
    await tearDownDisplay(tester, c);
  });

  testWidgets('steps and checklist accept append', (tester) async {
    final c = await pumpDisplay(tester);
    c.callTool('show', {
      'title': 'Lista',
      'body': [
        {
          'id': 'todo',
          'type': 'checklist',
          'items': ['[ ] Pan'],
        },
      ],
    });
    await settle(tester);
    final String r = c.callTool('update', {
      'id': 'todo',
      'append': ['[x] Leche'],
    });
    await settle(tester);
    expect(r, startsWith('ok:'));
    expect(find.text('Leche'), findsOneWidget);
    expect(c.getState(), contains('[x] "Leche"'));
    await tearDownDisplay(tester, c);
  });

  testWidgets('a view a bit too long shrinks to fit instead of being cut', (
    tester,
  ) async {
    final c = await pumpDisplay(tester);
    c.callTool('show', {
      'title': 'Algo larga',
      'body': [
        for (var i = 0; i < 14; i++) {'type': 'text', 'text': 'Línea $i'},
      ],
    });
    for (var i = 0; i < 16; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await settle(tester);
    expect(c.overflow, 0);
    expect(c.fit, lessThan(0.97));
    expect(c.fit, greaterThanOrEqualTo(0.62));
    expect(c.getState(), contains('shrunk to'));
    expect(c.getState(), isNot(contains('OVERFLOW')));

    // A short view goes back to full size.
    c.callTool('show', {
      'title': 'Corta',
      'body': [
        {'type': 'text', 'text': 'Hola'},
      ],
    });
    for (var i = 0; i < 16; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await settle(tester);
    expect(c.fit, 1);
    expect(c.getState(), isNot(contains('shrunk')));
    await tearDownDisplay(tester, c);
  });
}
