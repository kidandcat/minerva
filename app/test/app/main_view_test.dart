import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant_ui.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/remote/remote_assistant.dart';

/// The main screen's needs, with a real display; going home clears it as the desktop does.
class _FakeAssistant extends ChangeNotifier implements AssistantUi {
  @override
  final display = DisplayController();
  @override
  final presence = PresenceSignal();
  @override
  final screenKey = GlobalKey();
  @override
  bool ready = true;
  @override
  String? error;
  @override
  bool muted = false;
  @override
  String activity = '';
  @override
  String lastHeard = '';
  @override
  int backgroundJobs = 0;
  @override
  String linkNote = '';
  @override
  PinPrompt? pinPrompt;
  @override
  void submitPin(String pin) {}
  @override
  void cancelPin() {}

  int homes = 0;

  @override
  void goHome() {
    homes++;
    display.callTool('clear', const {});
  }

  @override
  void dispose() {
    display.dispose();
    presence.dispose();
    super.dispose();
  }
}

Future<_FakeAssistant> _pump(
  WidgetTester tester, {
  Size size = const Size(1280, 800),
  bool showDisplay = true,
  Widget? leading = const SizedBox(width: 120, height: 34),
  List<Widget>? actions,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final a = _FakeAssistant();
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: ListenableBuilder(
          listenable: Listenable.merge([a, a.display]),
          builder: (context, _) => MainView(
            assistant: a,
            showDisplay: showDisplay,
            leading: leading,
            actions: actions ?? [IconButton(onPressed: () {}, icon: const Icon(Icons.tune))],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return a;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _tearDown(WidgetTester tester, _FakeAssistant a) async {
  await tester.pumpWidget(const SizedBox());
  a.dispose();
}

final _home = find.byKey(StatusBar.homeKey);

void main() {
  setUp(() {
    PresenceView.debugResetProgramCache();
    PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');
  });
  tearDown(() {
    PresenceView.debugProgramLoader = null;
    PresenceView.debugResetProgramCache();
  });

  final views = <String, Map<String, dynamic>>{
    'show': {
      'title': 'Recetas',
      'body': [
        {'type': 'text', 'text': 'Tres recetas rápidas.'},
      ],
    },
    'form': {
      'title': 'Reserva',
      'id': 'reserva',
      'fields': [
        {'name': 'nombre', 'label': 'Nombre', 'type': 'text'},
      ],
    },
    'video': {'url': 'https://example.com/paseo.mp4', 'title': 'Paseo'},
  };

  for (final MapEntry(key: tool, value: args) in views.entries) {
    testWidgets('$tool: the home button under the view clears it', (tester) async {
      final a = await _pump(tester);
      expect(_home, findsNothing, reason: 'nothing on screen, no button');
      final emptyRect = tester.getRect(find.byType(DisplayView));

      expect(a.display.callTool(tool, args), startsWith('ok'));
      await _settle(tester);
      expect(_home, findsOneWidget);
      // The button sits in the status bar, under the view: the view keeps its whole size.
      expect(tester.getRect(find.byType(DisplayView)), emptyRect);
      expect(tester.getRect(_home).top, greaterThanOrEqualTo(emptyRect.bottom));
      expect(tester.getRect(_home).center.dx, lessThan(400), reason: 'bottom left, away from the orb');

      await tester.tap(_home);
      await _settle(tester);
      expect(a.homes, 1);
      expect(a.display.isEmpty, isTrue);
      expect(_home, findsNothing);
      expect(find.byType(PresenceView), findsOneWidget, reason: 'the idle orb is back');
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });
  }

  testWidgets('hidden while the display is shown elsewhere (orb/widget mode)', (tester) async {
    final a = await _pump(tester, showDisplay: false);
    expect(a.display.callTool('show', views['show']!), startsWith('ok'));
    await _settle(tester);
    expect(_home, findsNothing);
    await _tearDown(tester, a);
  });

  testWidgets('a view that does not fit still reports its overflow', (tester) async {
    final a = await _pump(tester);
    a.display.callTool('show', {
      'title': 'Lista larga',
      'body': [
        for (var i = 0; i < 80; i++) {'type': 'text', 'text': 'Línea $i'},
      ],
    });
    await _settle(tester);
    expect(_home, findsOneWidget);
    expect(a.display.overflow, greaterThan(0));
    expect(a.display.getState(), contains('OVERFLOW'));
    await _tearDown(tester, a);
  });

  testWidgets('fits a narrow phone bar with 3 usage dials, jobs and both actions', (tester) async {
    final a = await _pump(
      tester,
      size: const Size(360, 740),
      // Mirrors RemoteHome: 8px padding + 3 dials (34px) + 2 gaps (8.5px) = 127px.
      leading: const SizedBox(width: 127, height: 34),
      actions: [
        IconButton(onPressed: () {}, icon: const Icon(Icons.tune)),
        IconButton(onPressed: () {}, icon: const Icon(Icons.more_vert)),
      ],
    );
    a
      ..backgroundJobs = 3
      ..display.callTool('show', views['show']!);
    await _settle(tester);
    expect(_home, findsOneWidget);
    expect(tester.takeException(), isNull);
    await _tearDown(tester, a);
  });

  test('RemoteAssistant.goHome clears show and full-screen html views', () {
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(a.dispose);
    expect(a.display.callTool('html', {'html': '<p>hola</p>', 'full': true}), startsWith('ok'));
    expect(a.display.isEmpty, isFalse);
    a.goHome();
    expect(a.display.isEmpty, isTrue);
    expect(a.display.getState(), contains('display empty'));
  });
}
