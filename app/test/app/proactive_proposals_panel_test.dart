import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/proactive_proposals_panel.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/store/store.dart';

ProactiveProposal _proposal(
  int id, {
  String project = 'alpha',
  String? title,
  String? why,
  String? prompt,
}) =>
    ProactiveProposal(
      id: id,
      title: title ?? 'Mejorar cobertura de pruebas del módulo de sincronización remota #$id',
      project: project,
      why: why ??
          'Actualmente faltan pruebas de regresión para reconexiones y reconvergencia de estado, '
              'lo que hace fácil introducir fallos silenciosos al cambiar el protocolo de mensajes.',
      prompt: prompt ??
          'Añade pruebas unitarias y de widgets cubriendo reconexión tras pérdida de red, '
              'reintentos idempotentes y sincronización de tarjetas pendientes. Verifica que '
              'flutter analyze y flutter test pasen sin errores.',
      status: 'pending',
      createdAt: DateTime(2026, 12, 18, 10, id),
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

Widget _overlayHarness({
  required ValueNotifier<List<ProactiveProposal>> proposals,
  required Size size,
  double sideInset = 0,
  bool topOccupied = false,
  Future<void> Function(int id)? onLaunch,
  void Function(int id)? onDismiss,
}) =>
    MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SizedBox(
          width: size.width,
          height: size.height,
          child: ProactiveProposalsOverlay(
            proposals: proposals,
            screen: size,
            orbLayout: OrbLayout.of(size),
            sideInset: sideInset,
            topOccupied: topOccupied,
            onLaunch: onLaunch ?? (_) async {},
            onDismiss: onDismiss ?? (_) {},
          ),
        ),
      ),
    );

void main() {
  group('ProactiveProposalCard hover & tap expansion', () {
    testWidgets('desktop hover expands smoothly to show full title, reason and task detail, and collapses on exit',
        (tester) async {
      final p = _proposal(1);
      await tester.pumpWidget(_cardHarness(
        ProactiveProposalCard(
          key: ProactiveProposalCard.cardKey(p.id),
          proposal: p,
          onLaunch: () async {},
          onDismiss: () {},
        ),
        width: 240,
      ));

      final cardFinder = find.byKey(ProactiveProposalCard.cardKey(p.id));
      final collapsedHeight = tester.getSize(cardFinder).height;

      // Collapsed: compact 1-line title, 2-line why, no prompt detail shown.
      final collapsedTitle = tester.widget<Text>(find.byKey(ProactiveProposalCard.titleKey(p.id)));
      final collapsedWhy = tester.widget<Text>(find.byKey(ProactiveProposalCard.whyKey(p.id)));
      expect(collapsedTitle.maxLines, 1);
      expect(collapsedTitle.overflow, TextOverflow.ellipsis);
      expect(collapsedWhy.maxLines, 2);
      expect(collapsedWhy.overflow, TextOverflow.ellipsis);
      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsNothing);

      // Hover over card -> smoothly expands removing maxLines/overflow and showing prompt.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(cardFinder));
      await tester.pumpAndSettle();

      final expandedTitle = tester.widget<Text>(find.byKey(ProactiveProposalCard.titleKey(p.id)));
      final expandedWhy = tester.widget<Text>(find.byKey(ProactiveProposalCard.whyKey(p.id)));
      final expandedPrompt = tester.widget<Text>(find.byKey(ProactiveProposalCard.promptKey(p.id)));
      expect(expandedTitle.maxLines, isNull);
      expect(expandedTitle.overflow, isNull);
      expect(expandedWhy.maxLines, isNull);
      expect(expandedWhy.overflow, isNull);
      expect(expandedPrompt.maxLines, isNull);
      expect(expandedPrompt.overflow, isNull);
      expect(expandedPrompt.data, p.prompt);

      final expandedHeight = tester.getSize(cardFinder).height;
      expect(expandedHeight, greaterThan(collapsedHeight + 40));

      // Move pointer away -> smoothly collapses back.
      await mouse.moveTo(const Offset(500, 500));
      await tester.pumpAndSettle();

      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsNothing);
      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.titleKey(p.id))).maxLines, 1);
      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.whyKey(p.id))).maxLines, 2);
      expect(tester.getSize(cardFinder).height, closeTo(collapsedHeight, 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('mobile tap expands and pins full content, second tap collapses, and action chips do not toggle card',
        (tester) async {
      final p = _proposal(2);
      var launched = 0;
      var dismissed = 0;

      await tester.pumpWidget(_cardHarness(
        ProactiveProposalCard(
          key: ProactiveProposalCard.cardKey(p.id),
          proposal: p,
          onLaunch: () async => launched++,
          onDismiss: () => dismissed++,
        ),
        width: 240,
      ));

      final cardFinder = find.byKey(ProactiveProposalCard.cardKey(p.id));
      final collapsedHeight = tester.getSize(cardFinder).height;
      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsNothing);

      // Tap card body -> expands smoothly.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(p.id)));
      await tester.pumpAndSettle();

      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.titleKey(p.id))).maxLines, isNull);
      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.whyKey(p.id))).maxLines, isNull);
      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsOneWidget);
      final expandedHeight = tester.getSize(cardFinder).height;
      expect(expandedHeight, greaterThan(collapsedHeight + 40));

      // Tapping Launch or Dismiss chips triggers only their action without collapsing the card.
      await tester.tap(find.byKey(ProactiveProposalCard.launchKey(p.id)));
      await tester.pumpAndSettle();
      expect(launched, 1);
      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsOneWidget);

      await tester.tap(find.byKey(ProactiveProposalCard.dismissKey(p.id)));
      await tester.pumpAndSettle();
      expect(dismissed, 1);
      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsOneWidget);

      // Second tap on card body -> collapses cleanly back.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(p.id)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(p.id)), findsNothing);
      expect(tester.getSize(cardFinder).height, closeTo(collapsedHeight, 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('short card without task detail stays fixed; overflowing card without prompt still expands',
        (tester) async {
      final compact = _proposal(
        3,
        title: 'Título corto',
        why: 'Motivo breve.',
        prompt: '',
      );
      await tester.pumpWidget(_cardHarness(
        ProactiveProposalCard(
          key: ProactiveProposalCard.cardKey(compact.id),
          proposal: compact,
          onLaunch: () async {},
          onDismiss: () {},
        ),
        width: 280,
      ));

      final compactFinder = find.byKey(ProactiveProposalCard.cardKey(compact.id));
      final compactHeight = tester.getSize(compactFinder).height;
      await tester.tap(compactFinder);
      await tester.pumpAndSettle();
      expect(tester.getSize(compactFinder).height, compactHeight);
      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.titleKey(compact.id))).maxLines, 1);

      final longWhyNoPrompt = _proposal(
        4,
        title: 'Título suficientemente largo para superar una sola línea en la tarjeta compacta',
        why: 'Primera frase larga del motivo para forzar más de dos líneas completas dentro del ancho limitado '
            'de la tarjeta y verificar que se expande incluso cuando no hay prompt.',
        prompt: '',
      );
      await tester.pumpWidget(_cardHarness(
        ProactiveProposalCard(
          key: ProactiveProposalCard.cardKey(longWhyNoPrompt.id),
          proposal: longWhyNoPrompt,
          onLaunch: () async {},
          onDismiss: () {},
        ),
        width: 240,
      ));

      final longFinder = find.byKey(ProactiveProposalCard.cardKey(longWhyNoPrompt.id));
      final longCollapsed = tester.getSize(longFinder).height;
      await tester.tap(longFinder);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.titleKey(longWhyNoPrompt.id))).maxLines, isNull);
      expect(tester.widget<Text>(find.byKey(ProactiveProposalCard.whyKey(longWhyNoPrompt.id))).maxLines, isNull);
      expect(find.byKey(ProactiveProposalCard.promptKey(longWhyNoPrompt.id)), findsNothing);
      expect(tester.getSize(longFinder).height, greaterThan(longCollapsed + 20));
      expect(tester.takeException(), isNull);
    });

    testWidgets('shared ProjectCardExpansion keeps at most one proposal card expanded across tap and hover',
        (tester) async {
      final expansion = ProjectCardExpansion();
      addTearDown(expansion.dispose);
      final p1 = _proposal(
        10,
        title: 'Mejorar pruebas de red #10',
        why: 'Cubre reconexiones críticas.',
        prompt: 'Añade tests unitarios de reconexión.',
      );
      final p2 = _proposal(
        11,
        title: 'Revisar documentación #11',
        why: 'Actualiza el flujo de despliegue.',
        prompt: 'Actualiza el README del proyecto.',
      );

      await tester.pumpWidget(_cardHarness(
        SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
            ProactiveProposalCard(
              key: ProactiveProposalCard.cardKey(p1.id),
              proposal: p1,
              expansion: expansion,
              onLaunch: () async {},
              onDismiss: () {},
            ),
            const SizedBox(height: 8),
            ProactiveProposalCard(
              key: ProactiveProposalCard.cardKey(p2.id),
              proposal: p2,
              expansion: expansion,
              onLaunch: () async {},
              onDismiss: () {},
            ),
          ],
        ),
        ),
        width: 250,
      ));

      final card1 = find.byKey(ProactiveProposalCard.cardKey(p1.id));
      final card2 = find.byKey(ProactiveProposalCard.cardKey(p2.id));
      final collapsed1 = tester.getSize(card1).height;
      final collapsed2 = tester.getSize(card2).height;

      // Tap card 1 -> expands card 1.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(p1.id)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(p1.id)), findsOneWidget);
      expect(find.byKey(ProactiveProposalCard.promptKey(p2.id)), findsNothing);

      // Tap card 2 -> collapses card 1 and expands card 2.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(p2.id)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(p1.id)), findsNothing);
      expect(find.byKey(ProactiveProposalCard.promptKey(p2.id)), findsOneWidget);
      expect(tester.getSize(card1).height, closeTo(collapsed1, 0.5));

      // Hover card 1 -> collapses pinned card 2 and expands card 1.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(card1));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(p1.id)), findsOneWidget);
      expect(find.byKey(ProactiveProposalCard.promptKey(p2.id)), findsNothing);
      expect(tester.getSize(card2).height, closeTo(collapsed2, 0.5));

      // Leave pointer -> both collapse.
      await mouse.moveTo(const Offset(500, 500));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(p1.id)), findsNothing);
      expect(find.byKey(ProactiveProposalCard.promptKey(p2.id)), findsNothing);
      expect(tester.getSize(card1).height, closeTo(collapsed1, 0.5));
      expect(tester.getSize(card2).height, closeTo(collapsed2, 0.5));
    });
  });

  group('ProactiveProposalsOverlay desktop hover & mobile tap expansion', () {
    testWidgets('desktop splitTopBottom expands top and bottom cards on hover without overflow', (tester) async {
      const size = Size(1280, 748);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final proposals = ValueNotifier<List<ProactiveProposal>>([
        for (var i = 1; i <= 4; i++) _proposal(i),
      ]);
      addTearDown(proposals.dispose);

      await tester.pumpWidget(_overlayHarness(
        proposals: proposals,
        size: size,
        sideInset: 300,
      ));
      await tester.pump();

      final topCard = find.byKey(ProactiveProposalCard.cardKey(1));
      final bottomCard = find.byKey(ProactiveProposalCard.cardKey(3));
      final topCollapsed = tester.getRect(topCard);
      final bottomCollapsed = tester.getRect(bottomCard);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();

      // Hover top card -> expands downward showing full prompt.
      await mouse.moveTo(tester.getCenter(topCard));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(1)), findsOneWidget);
      final topExpanded = tester.getRect(topCard);
      expect(topExpanded.height, greaterThan(topCollapsed.height + 40));
      expect(topExpanded.top, closeTo(topCollapsed.top, 0.5));

      // Hover bottom card -> collapses top card and expands bottom card upward cleanly.
      await mouse.moveTo(tester.getCenter(bottomCard));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(1)), findsNothing);
      expect(find.byKey(ProactiveProposalCard.promptKey(3)), findsOneWidget);
      final bottomExpanded = tester.getRect(bottomCard);
      expect(bottomExpanded.height, greaterThan(bottomCollapsed.height + 40));
      expect(bottomExpanded.bottom, closeTo(bottomCollapsed.bottom, 0.5));

      // Move pointer away -> all cards collapse back to original bounds.
      await mouse.moveTo(Offset(size.width / 2, size.height / 2));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(3)), findsNothing);
      expect(tester.getRect(bottomCard).height, closeTo(bottomCollapsed.height, 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('desktop bottomScrollRow expands hovered card without vertical overflow', (tester) async {
      const size = Size(1280, 748);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final proposals = ValueNotifier<List<ProactiveProposal>>([
        for (var i = 1; i <= 4; i++) _proposal(i),
      ]);
      addTearDown(proposals.dispose);

      await tester.pumpWidget(_overlayHarness(
        proposals: proposals,
        size: size,
        sideInset: 300,
        topOccupied: true,
      ));
      await tester.pump();

      final card1 = find.byKey(ProactiveProposalCard.cardKey(1));
      final collapsedH = tester.getSize(card1).height;

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(card1));
      await tester.pumpAndSettle();

      expect(find.byKey(ProactiveProposalCard.promptKey(1)), findsOneWidget);
      expect(tester.getSize(card1).height, greaterThan(collapsedH + 40));
      expect(tester.takeException(), isNull);
    });

    testWidgets('mobile bottomColumn expands tapped card in place with accordion switching and no overflow',
        (tester) async {
      const size = Size(360, 688);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final proposals = ValueNotifier<List<ProactiveProposal>>([
        _proposal(1),
        _proposal(2),
      ]);
      addTearDown(proposals.dispose);

      await tester.pumpWidget(_overlayHarness(
        proposals: proposals,
        size: size,
      ));
      await tester.pump();

      final card1 = find.byKey(ProactiveProposalCard.cardKey(1));
      final card2 = find.byKey(ProactiveProposalCard.cardKey(2));
      final collapsed1 = tester.getSize(card1).height;
      final collapsed2 = tester.getSize(card2).height;

      // Tap card 1 -> expands showing full title, reason, and task detail.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(1)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(1)), findsOneWidget);
      expect(find.byKey(ProactiveProposalCard.promptKey(2)), findsNothing);
      expect(tester.getSize(card1).height, greaterThan(collapsed1 + 40));

      // Tap card 1 again -> collapses cleanly.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(1)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(1)), findsNothing);
      expect(tester.getSize(card1).height, closeTo(collapsed1, 0.5));

      // Tap card 2 -> expands card 2 while card 1 stays collapsed.
      await tester.tap(find.byKey(ProactiveProposalCard.whyKey(2)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProactiveProposalCard.promptKey(2)), findsOneWidget);
      expect(tester.getSize(card2).height, greaterThan(collapsed2 + 40));
      expect(tester.getSize(card1).height, closeTo(collapsed1, 0.5));
      expect(tester.takeException(), isNull);
    });
  });
}
