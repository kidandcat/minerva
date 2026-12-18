import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/project_icons.dart';
import 'package:minerva/app/project_status_text.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/projects/project_icon.dart';
import 'package:minerva/display/theme.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/workers.dart';

final _t0 = DateTime(2026, 12, 11, 12);

ProjectInfo _project(String name, String status, {String? stats, String? icon, WorkerInfo? worker}) => ProjectInfo(
      name: name,
      summary: status,
      status: status,
      stats: stats,
      icon: icon,
      worker: worker,
      runningWorkers: worker != null && worker.running ? [worker] : const [],
      modified: _t0.subtract(const Duration(minutes: 10)),
    );

Widget _cardHarness(Widget child, {double width = 260}) => MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    );

void main() {
  group('ProjectStatusMarkup parser', () {
    test('plain text and Unicode emojis have no markup and stay verbatim', () {
      const plain = 'Esperando confirmación del cliente.';
      expect(ProjectStatusMarkup.hasMarkup(plain), isFalse);
      final segs = ProjectStatusMarkup.parse(plain);
      expect(segs, hasLength(1));
      expect((segs.single as StatusTextSegment).text, plain);
      expect((segs.single as StatusTextSegment).color, isNull);

      const emoji = '🚀 165 usuarios (+86 30d) · ✅ 1.0.25';
      expect(ProjectStatusMarkup.hasMarkup(emoji), isFalse);
      expect(ProjectStatusMarkup.plainText(emoji), emoji);
    });

    test('resolves all supported vector icon shortcodes with semantic defaults', () {
      const input = ':users: :people: :sales: :euro: :up: :down: :live: :check: :warn: :star: :rocket:';
      expect(ProjectStatusMarkup.hasMarkup(input), isTrue);
      final icons = ProjectStatusMarkup.parse(input).whereType<StatusIconSegment>().toList();
      expect(icons.map((i) => i.icon).toList(), [
        Icons.people_outline,
        Icons.people_outline,
        Icons.payments_outlined,
        Icons.payments_outlined,
        Icons.trending_up,
        Icons.trending_down,
        Icons.check_circle_outline,
        Icons.check_circle_outline,
        Icons.warning_amber_rounded,
        Icons.star_outline,
        Icons.rocket_launch_outlined,
      ]);
      expect(icons[0].color, isNull); // :users: inherits base style color
      expect(icons[4].color, DisplayColors.positive); // :up:
      expect(icons[5].color, DisplayColors.negative); // :down:
      expect(icons[6].color, DisplayColors.positive); // :live:
      expect(icons[8].color, ProjectStatusMarkup.amber); // :warn:
      expect(icons[10].color, DisplayColors.accent); // :rocket:
    });

    test('resolves inline theme colors and applies enclosing color to nested icons', () {
      const input =
          '[green]+86 30d[/green] · [red]-3[/red] · [amber]revisar[/amber] · [blue]info[/blue] · [accent]beta[/accent] · [muted]gratis[/muted] · [red]:live: caída[/red]';
      final segs = ProjectStatusMarkup.parse(input);
      final texts = segs.whereType<StatusTextSegment>().where((s) => s.color != null).toList();
      expect(texts.map((t) => (t.text, t.color)).toList(), [
        ('+86 30d', DisplayColors.positive),
        ('-3', DisplayColors.negative),
        ('revisar', ProjectStatusMarkup.amber),
        ('info', ProjectStatusMarkup.blue),
        ('beta', DisplayColors.accent),
        ('gratis', DisplayColors.textMuted),
        (' caída', DisplayColors.negative),
      ]);
      final nestedIcon = segs.whereType<StatusIconSegment>().single;
      expect(nestedIcon.icon, Icons.check_circle_outline);
      expect(nestedIcon.color, DisplayColors.negative);
    });

    test('handles daily routine rich status format cleanly', () {
      const status = ':users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25';
      expect(ProjectStatusMarkup.hasMarkup(status), isTrue);
      expect(ProjectStatusMarkup.plainText(status), '165 (+86 30d · +11 24h) · 1 · 1.0.25');

      final segs = ProjectStatusMarkup.parse(status);
      final icons = segs.whereType<StatusIconSegment>().toList();
      expect(icons.map((i) => i.name), ['users', 'sales', 'live']);
      final green = segs.whereType<StatusTextSegment>().firstWhere((s) => s.color == DisplayColors.positive);
      expect(green.text, '+86 30d');
    });

    test('unknown tags, unclosed tags, mismatched tags and timestamps remain literal text', () {
      const tricky = '12:30:00 [unknown]ok[/unknown] [green]sin cerrar [amber]mal[/red] :desconocido:';
      expect(ProjectStatusMarkup.hasMarkup(tricky), isFalse);
      final segs = ProjectStatusMarkup.parse(tricky);
      expect(segs, hasLength(1));
      expect((segs.single as StatusTextSegment).text, tricky);
    });
  });

  group('ProjectStatusText widget', () {
    testWidgets('renders plain text as standard Text for 100% backwards compatibility', (tester) async {
      await tester.pumpWidget(_cardHarness(const ProjectStatusText('Texto plano sin marcas', maxLines: 3)));
      final textWidget = tester.widget<Text>(find.text('Texto plano sin marcas'));
      expect(textWidget.data, 'Texto plano sin marcas');
      expect(textWidget.maxLines, 3);
      expect(find.byType(Icon), findsNothing);
    });

    testWidgets('renders inline icons, colors and Unicode emojis via Text.rich', (tester) async {
      const status = '🚀 :users: 165 ([green]+86 30d[/green] · [muted]+11 24h[/muted]) · :sales: 1 · :live: 1.0.25';
      await tester.pumpWidget(_cardHarness(const ProjectStatusText(status, maxLines: 3)));

      expect(find.byIcon(Icons.people_outline), findsOneWidget);
      expect(find.byIcon(Icons.payments_outlined), findsOneWidget);
      expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
      expect(find.textContaining('🚀', findRichText: true), findsOneWidget);
      expect(find.textContaining('+86 30d', findRichText: true), findsOneWidget);

      final rich = tester.widget<Text>(find.byType(Text));
      expect(rich.textSpan, isNotNull);
      final spans = (rich.textSpan! as TextSpan).children!.whereType<TextSpan>().toList();
      expect(spans.any((s) => s.text == '+86 30d' && s.style?.color == DisplayColors.positive), isTrue);
      expect(spans.any((s) => s.text == '+11 24h' && s.style?.color == DisplayColors.textMuted), isTrue);
    });
  });

  group('ProjectCard multi-line status & hover/tap expansion', () {
    testWidgets('all densities default permanently to 2 lines and show 2-line metrics without truncating',
        (tester) async {
      const twoLine = ':users: 45 ([green]+25[/green]) · :sales: 0 · :live: 1.0';
      for (final density in ProjectDensity.values) {
        final proj = _project('arca', twoLine);
        await tester.pumpWidget(_cardHarness(
          ProjectCard(key: ValueKey(density), project: proj, density: density, now: _t0),
          width: 280,
        ));

        final statusText = tester.widget<ProjectStatusText>(find.byType(ProjectStatusText));
        expect(statusText.maxLines, 2, reason: 'collapsed $density should keep 2 lines');
        final collapsedHeight = tester.getSize(find.byType(ProjectCard)).height;
        final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
        expect(collapsedHeight, lessThanOrEqualTo(ProjectCard.extent(proj, density, scaler) + 0.01));

        // Fits cleanly within 2 lines -> tapping does not expand.
        await tester.tap(find.byType(ProjectCard));
        await tester.pumpAndSettle();
        expect(tester.getSize(find.byType(ProjectCard)).height, collapsedHeight);
      }
    });

    testWidgets('overflowing status expands smoothly on mouse hover (macOS) and collapses on exit', (tester) async {
      final longStatus = List.generate(10, (i) => 'bloque$i con métricas detalladas').join(' · ');
      await tester.pumpWidget(_cardHarness(
        ProjectCard(project: _project('arca', longStatus), density: ProjectDensity.full, now: _t0),
        width: 240,
      ));

      final collapsedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);

      // Hover over the card -> expands smoothly to full status.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(find.byType(ProjectCard)));
      await tester.pumpAndSettle();

      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, isNull);
      final expandedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(expandedHeight, greaterThan(collapsedHeight + 20));

      // Move mouse away -> collapses smoothly back.
      await mouse.moveTo(const Offset(500, 500));
      await tester.pumpAndSettle();
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);
      expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(collapsedHeight, 0.5));
    });

    testWidgets('overflowing status expands on tap, stays pinned across mouse exit, and collapses on second tap',
        (tester) async {
      const richLong =
          ':users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25 · '
          ':up: retención estable en iOS y Android con embudo de paywall monitorizado · '
          '[amber]:warn: revisar conversión semanal y capturas de tienda antes de publicar[/amber]';
      await tester.pumpWidget(_cardHarness(
        ProjectCard(project: _project('arca', richLong), density: ProjectDensity.full, now: _t0),
        width: 240,
      ));

      final collapsedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);

      // Tap to expand.
      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, isNull);
      final expandedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(expandedHeight, greaterThan(collapsedHeight + 20));
      expect(find.byIcon(Icons.people_outline), findsOneWidget);
      expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);

      // Second tap collapses cleanly back.
      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);
      expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(collapsedHeight, 0.5));
    });

    testWidgets('line density keeps 2 collapsed lines and expands on tap when status overflows 2 lines',
        (tester) async {
      const longStatus =
          ':users: 210 ([green]+40 30d[/green]) · :sales: 3 · :live: 1.4.1 · '
          'esperando revisión de tienda en producción con capturas actualizadas en iOS y Android para el lanzamiento';
      final proj = _project('oshimeku', longStatus);
      await tester.pumpWidget(_cardHarness(
        ProjectCard(project: proj, density: ProjectDensity.line, now: _t0),
        width: 240,
      ));

      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      final collapsedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(collapsedHeight, lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.line, scaler) + 0.01));
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);

      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      final expandedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(expandedHeight, greaterThan(collapsedHeight + 20));
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, isNull);

      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);
      expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(collapsedHeight, 0.5));
    });

    testWidgets('rich status icons respect ProjectCard.extent at textScaleFactor 1.0 and 1.3', (tester) async {
      const richStatus =
          ':users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25 · :rocket: listo para publicar';
      final proj = _project('arca', richStatus);

      for (final scale in [1.0, 1.3]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await tester.pumpWidget(_cardHarness(
          ProjectCard(project: proj, density: ProjectDensity.full, now: _t0),
          width: 240,
        ));
        final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
        final h = tester.getSize(find.byType(ProjectCard)).height;
        expect(h, lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler) + 0.01),
            reason: 'rich status card exceeded extent at scale $scale');
      }
    });

    test('ProjectIcon catalog normalizes aliases and resolves all curated Material icons', () {
      const expected = <(String, String, IconData)>[
        ('folder', 'folder', Icons.folder_outlined),
        ('phone', 'phone', Icons.smartphone_rounded),
        ('mobile', 'phone', Icons.smartphone_rounded),
        ('game', 'game', Icons.sports_esports_rounded),
        ('code', 'code', Icons.code_rounded),
        ('web', 'web', Icons.language_rounded),
        ('receipt', 'receipt', Icons.receipt_long_rounded),
        ('admin', 'receipt', Icons.receipt_long_rounded),
        ('home', 'home', Icons.home_rounded),
        ('family', 'home', Icons.home_rounded),
        ('health', 'health', Icons.favorite_rounded),
        ('hardware', 'hardware', Icons.memory_rounded),
        ('school', 'school', Icons.school_rounded),
        ('kids', 'school', Icons.school_rounded),
        ('business', 'business', Icons.business_center_rounded),
        ('work', 'business', Icons.business_center_rounded),
        ('rocket', 'rocket', Icons.rocket_launch_rounded),
        ('ai', 'ai', Icons.auto_awesome_rounded),
        ('auto_awesome', 'ai', Icons.auto_awesome_rounded),
      ];
      for (final (raw, canonical, iconData) in expected) {
        expect(ProjectIcon.normalize(' ${raw.toUpperCase()} '), canonical, reason: 'normalize($raw)');
        expect(ProjectIcons.resolve(raw), iconData, reason: 'resolve($raw)');
      }
      expect(ProjectIcon.normalize(null), isNull);
      expect(ProjectIcon.normalize(''), isNull);
      expect(ProjectIcon.normalize('unknown'), isNull);
      expect(ProjectIcons.resolve(null), Icons.folder_outlined);
      expect(ProjectIcons.resolve('unknown'), Icons.folder_outlined);
    });

    testWidgets('ProjectCard renders custom project icon for idle and active cards, defaulting to folder',
        (tester) async {
      await tester.pumpWidget(_cardHarness(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ProjectCard(project: _project('arca', 'Live', icon: 'phone'), density: ProjectDensity.full, now: _t0),
            ProjectCard(
              project: _project(
                'minerva',
                'Running',
                icon: 'ai',
                worker: WorkerInfo(id: 1, title: 'Build', status: 'running', started: _t0),
              ),
              density: ProjectDensity.full,
              now: _t0,
            ),
            ProjectCard(project: _project('plain', 'Sin icono'), density: ProjectDensity.full, now: _t0),
          ],
        ),
        width: 260,
      ));

      expect(find.byIcon(Icons.smartphone_rounded), findsOneWidget);
      expect(find.byIcon(Icons.auto_awesome_rounded), findsOneWidget);
      expect(find.byIcon(Icons.folder_outlined), findsOneWidget);
    });

    testWidgets('shared ProjectCardExpansion keeps at most one card expanded across tap and hover', (tester) async {
      final expansion = ProjectCardExpansion();
      addTearDown(expansion.dispose);
      final longA = List.generate(5, (i) => 'alfa$i con métricas detalladas').join(' · ');
      final longB = List.generate(5, (i) => 'beta$i con métricas detalladas').join(' · ');

      await tester.pumpWidget(_cardHarness(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ProjectCard(
              key: const ValueKey('card-a'),
              project: _project('alfa', longA, icon: 'phone'),
              density: ProjectDensity.full,
              now: _t0,
              expansion: expansion,
            ),
            const SizedBox(height: 8),
            ProjectCard(
              key: const ValueKey('card-b'),
              project: _project('beta', longB, icon: 'game'),
              density: ProjectDensity.full,
              now: _t0,
              expansion: expansion,
            ),
          ],
        ),
        width: 240,
      ));

      final finderA = find.byKey(const ValueKey('card-a'));
      final finderB = find.byKey(const ValueKey('card-b'));
      final collapsedA = tester.getSize(finderA).height;
      final collapsedB = tester.getSize(finderB).height;

      // Tap A -> A expands.
      await tester.tap(finderA);
      await tester.pumpAndSettle();
      expect(tester.getSize(finderA).height, greaterThan(collapsedA + 20));
      expect(tester.getSize(finderB).height, closeTo(collapsedB, 0.5));

      // Tap B -> A collapses automatically and B expands.
      await tester.tap(finderB);
      await tester.pumpAndSettle();
      expect(tester.getSize(finderA).height, closeTo(collapsedA, 0.5));
      expect(tester.getSize(finderB).height, greaterThan(collapsedB + 20));

      // Hover A -> B (even though pinned!) collapses automatically and A expands.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(finderA));
      await tester.pumpAndSettle();
      expect(tester.getSize(finderA).height, greaterThan(collapsedA + 20));
      expect(tester.getSize(finderB).height, closeTo(collapsedB, 0.5));

      // Move pointer away -> A collapses and B remains collapsed.
      await mouse.moveTo(const Offset(500, 500));
      await tester.pumpAndSettle();
      expect(tester.getSize(finderA).height, closeTo(collapsedA, 0.5));
      expect(tester.getSize(finderB).height, closeTo(collapsedB, 0.5));
    });

    testWidgets('card with stats shows stats (up to 2 lines) collapsed and compact stats + full status expanded',
        (tester) async {
      const stats = ':users: 45 ([green]+29 30d[/green] · +0 24h) · :sales: 0/100 · :live: 1.0.17';
      const status = 'Hecho: actualizadas las descripciones de Arca en Google Play a 30 documentos/mes.';
      final proj = _project('arca', status, stats: stats, icon: 'phone');

      await tester.pumpWidget(_cardHarness(
        ProjectCard(project: proj, density: ProjectDensity.full, now: _t0),
        width: 260,
      ));

      // Collapsed: shows stats up to 2 lines and hides status.
      final collapsedText = tester.widget<ProjectStatusText>(find.byType(ProjectStatusText));
      expect(collapsedText.text, stats);
      expect(collapsedText.maxLines, 2);
      expect(find.byIcon(Icons.people_outline), findsOneWidget);
      expect(find.byIcon(Icons.payments_outlined), findsOneWidget);
      expect(find.textContaining('30 documentos/mes', findRichText: true), findsNothing);

      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      final collapsedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(collapsedHeight, lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler) + 0.01));

      // Even though stats fits in 2 lines without overflowing, hover expands to reveal compact stats + full status.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(find.byType(ProjectCard)));
      await tester.pumpAndSettle();

      expect(find.byKey(ProjectCard.expandedStatsKey), findsOneWidget);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsOneWidget);
      expect(tester.widget<ProjectStatusText>(find.byKey(ProjectCard.expandedStatsKey)).text, stats);
      expect(tester.widget<ProjectStatusText>(find.byKey(ProjectCard.expandedStatusKey)).text, status);
      expect(find.textContaining('30 documentos/mes'), findsOneWidget);
      final expandedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(expandedHeight, greaterThan(collapsedHeight + 16));
      // Compact stats sits above full status.
      expect(
        tester.getTopLeft(find.byKey(ProjectCard.expandedStatsKey)).dy,
        lessThan(tester.getTopLeft(find.byKey(ProjectCard.expandedStatusKey)).dy),
      );

      // Moving pointer away collapses back to stats only.
      await mouse.moveTo(const Offset(500, 500));
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
      expect(find.textContaining('30 documentos/mes'), findsNothing);
      expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(collapsedHeight, 0.5));
    });

    testWidgets('line density with stats keeps 2 collapsed lines and shows compact stats + full status on tap',
        (tester) async {
      const stats = ':users: 169 ([green]+91 30d[/green] · +8 24h) · :sales: 0 · :live: 1.0.26';
      const status = 'Hecho: Animux 1.0.26 publicada en Google Play y enviada a App Store.';
      final proj = _project('animux', status, stats: stats, icon: 'phone');

      await tester.pumpWidget(_cardHarness(
        ProjectCard(project: proj, density: ProjectDensity.line, now: _t0),
        width: 260,
      ));

      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      final collapsedHeight = tester.getSize(find.byType(ProjectCard)).height;
      expect(collapsedHeight, lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.line, scaler) + 0.01));
      expect(tester.widget<ProjectStatusText>(find.byType(ProjectStatusText)).maxLines, 2);
      expect(find.byIcon(Icons.people_outline), findsOneWidget);
      expect(find.byIcon(Icons.payments_outlined), findsOneWidget);
      expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);

      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.expandedStatsKey), findsOneWidget);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsOneWidget);
      expect(find.textContaining('Animux 1.0.26 publicada'), findsOneWidget);
      expect(tester.getSize(find.byType(ProjectCard)).height, greaterThan(collapsedHeight + 20));

      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
      expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(collapsedHeight, 0.5));
    });

    testWidgets('stats card respects ProjectCard.extent at textScaleFactor 1.0 and 1.3', (tester) async {
      const stats = ':users: 45 ([green]+29 30d[/green] · +0 24h) · :sales: 0/100 · :live: 1.0.17 · :warn: [amber]falta clave RC[/amber]';
      final proj = _project('arca', 'Último despliegue completado.', stats: stats, icon: 'phone');

      for (final scale in [1.0, 1.3]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await tester.pumpWidget(_cardHarness(
          ProjectCard(project: proj, density: ProjectDensity.full, now: _t0),
          width: 240,
        ));
        final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
        final h = tester.getSize(find.byType(ProjectCard)).height;
        expect(h, lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler) + 0.01),
            reason: 'stats card exceeded extent at scale $scale');
      }
    });

    testWidgets('accordion expansion works between a stats card and a plain status card', (tester) async {
      final expansion = ProjectCardExpansion();
      addTearDown(expansion.dispose);
      final longStatus = List.generate(5, (i) => 'bloque$i con texto largo').join(' · ');

      await tester.pumpWidget(_cardHarness(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ProjectCard(
              key: const ValueKey('card-stats'),
              project: _project('arca', 'Hecho: límite gratis a 30 docs.', stats: ':users: 45 · :live: 1.0.17'),
              density: ProjectDensity.full,
              now: _t0,
              expansion: expansion,
            ),
            const SizedBox(height: 8),
            ProjectCard(
              key: const ValueKey('card-plain'),
              project: _project('kernite', longStatus),
              density: ProjectDensity.full,
              now: _t0,
              expansion: expansion,
            ),
          ],
        ),
        width: 240,
      ));

      final statsCard = find.byKey(const ValueKey('card-stats'));
      final plainCard = find.byKey(const ValueKey('card-plain'));
      final collapsedPlain = tester.getSize(plainCard).height;

      await tester.tap(statsCard);
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.expandedStatusKey), findsOneWidget);
      expect(tester.getSize(plainCard).height, closeTo(collapsedPlain, 0.5));

      await tester.tap(plainCard);
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
      expect(tester.getSize(plainCard).height, greaterThan(collapsedPlain + 20));
    });

    testWidgets('active running-worker ProjectCard stays compact collapsed and expands full title and note on tap',
        (tester) async {
      const longTitle = 'Migración del backend a Kernite con pruebas';
      final longProgress = List.generate(
        5,
        (i) => 'Paso ${i + 1}: pruebas OK.',
      ).join('\n');
      final worker = WorkerInfo(
        id: 42,
        title: longTitle,
        status: 'running',
        started: _t0.subtract(const Duration(minutes: 2)),
        model: 'Claude · Opus 5.5',
        project: 'kernite3d',
        progress: longProgress,
      );
      final proj = _project('kernite3d', 'En marcha', worker: worker);

      Future<void> settleFrames() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
      }

      for (final density in [ProjectDensity.full, ProjectDensity.snug]) {
        await tester.pumpWidget(_cardHarness(
          SingleChildScrollView(
            child: ProjectCard(key: ValueKey('active-$density'), project: proj, density: density, now: _t0),
          ),
          width: 260,
        ));
        await settleFrames();

        final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
        final collapsedH = tester.getSize(find.byType(ProjectCard)).height;
        expect(collapsedH, lessThanOrEqualTo(ProjectCard.extent(proj, density, scaler) + 0.01),
            reason: 'collapsed active $density exceeded extent');
        expect(find.byKey(ProjectCard.activeNoteKey), findsNothing);

        await tester.tap(find.byType(ProjectCard));
        await settleFrames();

        final note = tester.widget<Text>(find.byKey(ProjectCard.activeNoteKey));
        final title = tester.widget<Text>(find.byKey(ProjectCard.activeTitleKey));
        expect(note.maxLines, isNull);
        expect(note.overflow, isNull);
        expect(note.data, longProgress);
        expect(title.maxLines, isNull);
        expect(title.overflow, isNull);
        expect(tester.getSize(find.byType(ProjectCard)).height, greaterThan(collapsedH + 40));

        await tester.tap(find.byType(ProjectCard));
        await settleFrames();
        expect(find.byKey(ProjectCard.activeNoteKey), findsNothing);
        expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(collapsedH, 0.5));
      }
    });

    testWidgets(
        'ProjectCard lightbulb button sits cleanly in header, stays within extent, and triggers without toggling expansion',
        (tester) async {
      const longStatus =
          'Primera línea de estado con suficiente detalle para forzar varias líneas y activar la expansión en la tarjeta. '
          'Segunda frase larga para garantizar desbordamiento en modo colapsado.';
      final idleProj = ProjectInfo(
        name: 'minerva-core',
        summary: 'Resumen',
        status: longStatus,
        stats: ':users: 120 · :live: 2.0',
        icon: 'ai',
        todos: [TodoItem(id: 1, project: 'minerva-core', text: 'Añadir tests', done: false, createdAt: _t0)],
        modified: _t0.subtract(const Duration(minutes: 12)),
      );
      final activeWorker = WorkerInfo(
        id: 7,
        title: 'Tarea activa con título largo para poder expandir la tarjeta si se toca fuera',
        status: 'running',
        started: _t0.subtract(const Duration(minutes: 4)),
        model: 'Claude · Opus 5.5',
        project: 'minerva-core',
        progress: 'Línea 1\nLínea 2\nLínea 3\nLínea 4',
      );
      final activeProj = _project('minerva-core', 'En marcha', worker: activeWorker);

      var taps = 0;
      await tester.pumpWidget(_cardHarness(
        ProjectCard(
          project: idleProj,
          density: ProjectDensity.full,
          now: _t0,
          onTriggerProactive: () => taps++,
        ),
        width: 220,
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      final cardRect = tester.getRect(find.byType(ProjectCard));
      expect(cardRect.height, lessThanOrEqualTo(ProjectCard.extent(idleProj, ProjectDensity.full, scaler) + 0.01));

      final btn = find.byKey(ProjectCard.proactiveButtonKey('minerva-core'));
      final badge = find.byKey(ProjectCard.todoBadgeKey('minerva-core'));
      expect(btn, findsOneWidget);
      expect(badge, findsOneWidget);
      // Lightbulb sits to the right of the todo badge with no horizontal overlap.
      expect(tester.getRect(btn).left, greaterThan(tester.getRect(badge).right));
      // Wrapped in ExcludeFocus so Space bar never activates it.
      expect(find.descendant(of: btn, matching: find.byType(ExcludeFocus)), findsOneWidget);

      // Tapping the lightbulb invokes callback WITHOUT expanding the idle card.
      await tester.tap(btn);
      await tester.pumpAndSettle();
      expect(taps, 1);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
      expect(tester.getSize(find.byType(ProjectCard)).height, closeTo(cardRect.height, 0.5));

      // While proactiveGenerating is true, spinner shows and taps are ignored without expanding.
      await tester.pumpWidget(_cardHarness(
        ProjectCard(
          project: idleProj,
          density: ProjectDensity.full,
          now: _t0,
          onTriggerProactive: () => taps++,
          proactiveGenerating: true,
          proactiveBusy: true,
        ),
        width: 220,
      ));
      await tester.pump();
      expect(find.byKey(ProjectCard.proactiveSpinnerKey('minerva-core')), findsOneWidget);
      await tester.tap(btn);
      await tester.pump(const Duration(milliseconds: 220));
      expect(taps, 1);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);

      // Active worker card also renders lightbulb cleanly within extent and absorbs taps without expanding.
      await tester.pumpWidget(_cardHarness(
        ProjectCard(
          project: activeProj,
          density: ProjectDensity.full,
          now: _t0,
          onTriggerProactive: () => taps++,
        ),
        width: 220,
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      final activeH = tester.getSize(find.byType(ProjectCard)).height;
      expect(activeH, lessThanOrEqualTo(ProjectCard.extent(activeProj, ProjectDensity.full, scaler) + 0.01));
      await tester.tap(btn);
      await tester.pump(const Duration(milliseconds: 220));
      expect(taps, 2);
      expect(find.byKey(ProjectCard.activeNoteKey), findsNothing);
    });
  });
}
