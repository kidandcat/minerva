import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant_ui.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/workers.dart';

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
  String assistantName = 'Minerva';
  @override
  bool muted = false;
  @override
  bool micMuted = false;
  @override
  String activity = '';
  @override
  String lastHeard = '';
  int _backgroundJobs = 0;
  @override
  int get backgroundJobs => _backgroundJobs;
  set backgroundJobs(int v) {
    _backgroundJobs = v;
    notifyListeners();
  }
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
  void toggleMicMute() {
    micMuted = !micMuted;
    notifyListeners();
  }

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
  bool showMicButton = false,
  Widget? leading = const SizedBox(width: 120, height: 34),
  Widget? board,
  List<Widget>? actions,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final a = _FakeAssistant();
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: ListenableBuilder(
          listenable: Listenable.merge([a, a.display]),
          builder: (context, _) => MainView(
            assistant: a,
            showDisplay: showDisplay,
            showMicButton: showMicButton,
            leading: leading,
            board: board,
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
final _mic = find.byKey(StatusBar.micMuteKey);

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

  group('MainView with board', () {
    late Directory tmp;
    late Store store;
    late Workers workers;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-main-view-board');
      store = Store.memory(tmp.path);
      workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: (_) {},
      );
      for (var i = 0; i < 16; i++) {
        File('${tmp.path}/projects/proj-${i.toString().padLeft(2, '0')}/README.md')
          ..createSync(recursive: true)
          ..writeAsStringSync('Estado inicial $i.\n');
      }
      store.db.execute(
        'INSERT INTO workers(title, task, status, session_id, started, progress, kind) '
        "VALUES ('Control pantalla', 't', 'running', 's', ?, 'Mirando Chrome.', 'computer')",
        [Store.now() - 15000],
      );
    });

    tearDown(() {
      workers.dispose();
      store.close();
      tmp.deleteSync(recursive: true);
    });

    testWidgets('idle wide view shows both columns + top ad-hoc strip; showing display hides them and restores on home',
        (tester) async {
      final a = await _pump(
        tester,
        size: const Size(1512, 850),
        board: ProjectsPanel(workers: workers),
      );
      a.backgroundJobs = 1;
      await tester.pump();

      expect(find.byType(ProjectCard), findsNWidgets(16));
      expect(find.byType(AdHocWorkerCard), findsOneWidget);
      expect(find.text('1 worker trabajando'), findsNothing);
      expect(tester.takeException(), isNull);

      expect(a.display.callTool('show', views['show']!), startsWith('ok'));
      await _settle(tester);
      expect(find.byType(ProjectCard), findsNothing);
      expect(find.byType(AdHocWorkerCard), findsNothing);
      expect(find.text('1 worker trabajando'), findsOneWidget);
      expect(_home, findsOneWidget);

      await tester.tap(_home);
      await _settle(tester);
      expect(find.byType(ProjectCard), findsNWidgets(16));
      expect(find.byType(AdHocWorkerCard), findsOneWidget);
      expect(find.text('1 worker trabajando'), findsNothing);
      await _tearDown(tester, a);
    });

    testWidgets('narrow window hides side project columns, keeps top ad-hoc strip and shows status bar jobs',
        (tester) async {
      final a = await _pump(
        tester,
        size: const Size(480, 700),
        leading: null,
        board: ProjectsPanel(workers: workers),
      );
      a.backgroundJobs = 1;
      await tester.pump();

      expect(find.byType(ProjectCard), findsNothing);
      expect(find.byType(AdHocWorkerCard), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });
  });

  group('mic mute button & shortcut', () {
    testWidgets('hidden when showMicButton is false; toggles micMuted and pill when true', (tester) async {
      final off = await _pump(tester, showMicButton: false);
      expect(_mic, findsNothing);
      await _tearDown(tester, off);

      final a = await _pump(tester, showMicButton: true);
      expect(_mic, findsOneWidget);
      expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
      expect(find.text('Micro silenciado'), findsNothing);

      await tester.tap(_mic);
      await tester.pump();
      expect(a.micMuted, isTrue);
      expect(a.muted, isFalse);
      expect(find.byIcon(Icons.mic_off_rounded), findsOneWidget);
      expect(find.text('Micro silenciado'), findsOneWidget);

      await tester.tap(_mic);
      await tester.pump();
      expect(a.micMuted, isFalse);
      expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
      expect(find.text('Micro silenciado'), findsNothing);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('uses compact icon-only button on narrow windows and when output is muted', (tester) async {
      final narrow = await _pump(tester, size: const Size(480, 700), leading: null, showMicButton: true);
      narrow.toggleMicMute();
      await tester.pump();
      expect(_mic, findsOneWidget);
      expect(find.byIcon(Icons.mic_off_rounded), findsOneWidget);
      expect(find.text('Micro silenciado'), findsNothing);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, narrow);

      final wide = await _pump(tester, showMicButton: true);
      wide.muted = true;
      wide.toggleMicMute();
      await tester.pump();
      expect(_mic, findsOneWidget);
      expect(find.byIcon(Icons.mic_off_rounded), findsOneWidget);
      expect(find.text('Micro silenciado'), findsNothing);
      expect(find.textContaining('Silenciada'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, wide);
    });

    testWidgets('⌘⇧M toggles micMuted in idle and with a form TextField focused; other combos ignored', (tester) async {
      final a = await _pump(tester, showMicButton: true);

      // Plain M, Shift+M, and ⌘M must not toggle.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      expect(a.micMuted, isFalse);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(a.micMuted, isFalse);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(a.micMuted, isFalse);

      // ⌘⇧M toggles in idle.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(a.micMuted, isTrue);

      // Also toggles when a form TextField is focused.
      expect(a.display.callTool('form', views['form']!), startsWith('ok'));
      await _settle(tester);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(a.micMuted, isFalse);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });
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

  test('RemoteAssistant applies state mic_muted without setting muted', () {
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(a.dispose);
    a.handleMessage({'t': 'state', 'mode': 'idle', 'muted': false, 'mic_muted': true, 'wake': false});
    expect(a.micMuted, isTrue);
    expect(a.presence.micMuted, isTrue);
    expect(a.muted, isFalse);
    expect(a.presence.muted, isFalse);
  });
}
