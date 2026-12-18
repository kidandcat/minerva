import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant_ui.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/model_picker.dart';
import 'package:minerva/app/proactive_proposals_panel.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/app/wake_settings.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/main.dart' show VoiceButton;
import 'package:minerva/voice/wake_word.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/presence/presence.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/telegram/telegram_proactive.dart';
import 'package:minerva/todos/todos.dart';
import 'package:minerva/usage/usage.dart';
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
  bool foreignVoice = false;
  int confirmOwnerCalls = 0;

  @override
  void confirmOwner() {
    confirmOwnerCalls++;
    notifyListeners();
  }

  bool canCancel = false;
  int cancelListeningCalls = 0;

  @override
  bool get canCancelListening => canCancel || foreignVoice;

  @override
  void cancelListening() {
    cancelListeningCalls++;
    foreignVoice = false;
    canCancel = false;
    notifyListeners();
  }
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

  final pendingProposalsNotifier = ValueNotifier<List<ProactiveProposal>>(const []);
  @override
  ValueListenable<List<ProactiveProposal>> get pendingProposals => pendingProposalsNotifier;

  final generatingProactiveNotifier = ValueNotifier<bool>(false);
  @override
  ValueListenable<bool> get generatingProactive => generatingProactiveNotifier;

  final generatingProactiveProjectNotifier = ValueNotifier<String?>(null);
  @override
  ValueListenable<String?> get generatingProactiveProject => generatingProactiveProjectNotifier;

  final launchedProposals = <int>[];
  final dismissedProposals = <int>[];
  int triggerProactiveCalls = 0;
  final triggerProactiveProjects = <String?>[];
  Future<void> Function(int id)? onLaunchProposal;
  void Function(int id)? onDismissProposal;
  Future<void> Function({String? project})? onTriggerProactive;

  @override
  int? activeProjectViewId;
  final openedProjectViews = <int>[];
  final dismissedProjectViews = <int>[];
  Future<void> Function(int id)? onOpenProjectView;
  void Function(int id)? onDismissProjectView;

  @override
  Future<void> openProjectView(int id) async {
    openedProjectViews.add(id);
    activeProjectViewId = id;
    if (onOpenProjectView != null) {
      await onOpenProjectView!(id);
    }
    notifyListeners();
  }

  @override
  void dismissProjectView(int id) {
    dismissedProjectViews.add(id);
    if (activeProjectViewId == id) {
      activeProjectViewId = null;
      display.callTool('clear', const {});
    }
    onDismissProjectView?.call(id);
    notifyListeners();
  }

  @override
  void dismissActiveProjectView() {
    final id = activeProjectViewId;
    if (id != null) {
      dismissProjectView(id);
    } else {
      goHome();
    }
  }

  @override
  Future<void> triggerProactiveNow({String? project}) async {
    triggerProactiveCalls++;
    triggerProactiveProjects.add(project);
    if (onTriggerProactive != null) {
      await onTriggerProactive!(project: project);
    }
  }

  @override
  Future<void> launchProactiveProposal(int id) async {
    launchedProposals.add(id);
    if (onLaunchProposal != null) {
      await onLaunchProposal!(id);
      return;
    }
    pendingProposalsNotifier.value = [
      for (final p in pendingProposalsNotifier.value)
        if (p.id != id) p,
    ];
  }

  @override
  void dismissProactiveProposal(int id) {
    dismissedProposals.add(id);
    if (onDismissProposal != null) {
      onDismissProposal!(id);
      return;
    }
    pendingProposalsNotifier.value = [
      for (final p in pendingProposalsNotifier.value)
        if (p.id != id) p,
    ];
  }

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
    pendingProposalsNotifier.dispose();
    generatingProactiveNotifier.dispose();
    generatingProactiveProjectNotifier.dispose();
    display.dispose();
    presence.dispose();
    super.dispose();
  }
}

class _FakeUsageSource extends ChangeNotifier implements UsageSource {
  @override
  List<ProviderUsage> shown = const [];
}

Future<_FakeAssistant> _pump(
  WidgetTester tester, {
  _FakeAssistant? assistant,
  Size size = const Size(1280, 800),
  double compactOrb = 180,
  bool showDisplay = true,
  bool micKeys = false,
  bool orbTap = false,
  Widget? leading = const SizedBox(width: 120, height: 34),
  Widget? board,
  bool reserveTopForWorkers = false,
  List<Widget>? actions,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final a = assistant ?? _FakeAssistant();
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
            compactOrb: compactOrb,
            showDisplay: showDisplay,
            micKeys: micKeys,
            orbTap: orbTap,
            leading: leading,
            board: board,
            reserveTopForWorkers: reserveTopForWorkers,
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


class _FakeSettings extends ChangeNotifier implements AssistantSettings {
  @override
  String assistantName = defaultAssistantName;
  @override
  List<String> wakeAliases = [...WakeWord.defaultMinervaAliases];
  @override
  WakeMode wakeMode = defaultWakeMode;
  @override
  List<String> recentHeard = const [];
  @override
  Future<void> setWakeIdentity({required String name, required List<String> aliases}) async {}
  @override
  void setWakeMode(WakeMode mode) {}
  @override
  ModelChoice get brainModel => defaultBrainModel;
  @override
  ModelChoice get workerModel => defaultWorkerModel;
  @override
  ModelChoice get computerModel => defaultComputerModel;
  @override
  ModelChoice get activeBrainModel => defaultBrainModel;
  @override
  List<ModelChoice> get brainFallbacks => const [];
  @override
  List<ModelChoice> get workerFallbacks => const [];
  @override
  List<ModelChoice> get computerFallbacks => const [];
  @override
  Set<BrainProvider> get unavailableProviders => const {};
  @override
  String? get fastUnavailable => null;
  @override
  ModelCatalog? catalogFor(BrainProvider provider) => null;
  @override
  ProviderOut? providerOut(BrainProvider provider) => null;
  @override
  void setBrainModel(ModelChoice choice) {}
  @override
  void setWorkerModel(ModelChoice choice) {}
  @override
  void setComputerModel(ModelChoice choice) {}
  @override
  void setBrainFallbacks(List<ModelChoice> fallbacks) {}
  @override
  void setWorkerFallbacks(List<ModelChoice> fallbacks) {}
  @override
  void setComputerFallbacks(List<ModelChoice> fallbacks) {}
  @override
  Future<void> setLanguage(String? code) async {}
  @override
  int voice = defaultVoice;
  @override
  void setVoice(int v) {
    voice = validVoice(v) ?? voice;
    notifyListeners();
  }

  @override
  bool telegramProactive = true;

  @override
  void setTelegramProactive(bool enabled) {
    telegramProactive = enabled;
    notifyListeners();
  }
}

final _home = find.byKey(StatusBar.homeKey);
final _micNote = find.byKey(StatusBar.micMutedKey);
final _orbTap = find.byKey(MainView.orbTapKey);
final _confirmOwner = find.byKey(MainView.confirmOwnerKey);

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

  testWidgets('hidden while the display is shown elsewhere (orb mode)', (tester) async {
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

    testWidgets('with the board around it, a click on the orb still toggles micMuted; cards keep theirs',
        (tester) async {
      final a = await _pump(
        tester,
        size: const Size(1512, 850),
        micKeys: true,
        board: ProjectsPanel(workers: workers),
      );
      await tester.pump();
      expect(find.byType(ProjectCard), findsNWidgets(16));
      // The view is 1512×798 above the status bar.
      await tester.tapAt(const Offset(756, 399));
      await tester.pump();
      expect(a.micMuted, isTrue);
      await tester.tap(find.byType(ProjectCard).first, warnIfMissed: false);
      await tester.pump();
      expect(a.micMuted, isTrue);
      await tester.tapAt(const Offset(756, 399));
      await tester.pump();
      expect(a.micMuted, isFalse);
      expect(tester.takeException(), isNull);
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

  group('mic mute keys (space bar, ⌘⇧M), no button', () {
    Future<void> space(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
    }

    Future<void> cmdShiftM(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
    }

    testWidgets('no mute button in the status bar; a note only while the mic is muted', (tester) async {
      final a = await _pump(tester, micKeys: true);
      expect(_micNote, findsNothing);
      expect(find.byIcon(Icons.mic_none_rounded), findsNothing);
      expect(find.byIcon(Icons.mic_off_rounded), findsNothing);
      expect(find.byType(TextButton), findsNothing);

      a.toggleMicMute();
      await tester.pump();
      expect(_micNote, findsOneWidget);
      expect(find.text('Micro silenciado · espacio para activarlo'), findsOneWidget);
      expect(find.descendant(of: _micNote, matching: find.byType(ButtonStyleButton)), findsNothing);
      expect(find.descendant(of: _micNote, matching: find.byType(IconButton)), findsNothing);
      // Tapping the note does nothing.
      await tester.tap(_micNote);
      await tester.pump();
      expect(a.micMuted, isTrue);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('space bar toggles micMuted while the view has the keyboard', (tester) async {
      final a = await _pump(tester, micKeys: true);
      await space(tester);
      expect(a.micMuted, isTrue);
      expect(a.muted, isFalse);
      await space(tester);
      expect(a.micMuted, isFalse);

      // With modifiers it is not the mute key.
      for (final mod in [LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.altLeft]) {
        await tester.sendKeyDownEvent(mod);
        await space(tester);
        await tester.sendKeyUpEvent(mod);
        await tester.pump();
        expect(a.micMuted, isFalse, reason: '$mod+space');
      }

      // Holding it down toggles once (repeats are ignored).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(a.micMuted, isTrue);
      await space(tester);
      expect(a.micMuted, isFalse);

      // Also with a view on screen.
      expect(a.display.callTool('show', views['show']!), startsWith('ok'));
      await _settle(tester);
      await space(tester);
      expect(a.micMuted, isTrue);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('space bar types in a text field instead of muting; ⌘⇧M still toggles', (tester) async {
      final a = await _pump(tester, micKeys: true);
      expect(a.display.callTool('form', views['form']!), startsWith('ok'));
      await _settle(tester);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await space(tester);
      expect(a.micMuted, isFalse);

      await cmdShiftM(tester);
      expect(a.micMuted, isTrue);
      await cmdShiftM(tester);
      expect(a.micMuted, isFalse);

      // Out of the field the space bar mutes again.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await space(tester);
      expect(a.micMuted, isTrue);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('⌘⇧M toggles; plain M, ⇧M and ⌘M do not', (tester) async {
      final a = await _pump(tester, micKeys: true);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
      for (final mod in [LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.metaLeft]) {
        await tester.sendKeyDownEvent(mod);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyM);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyM);
        await tester.sendKeyUpEvent(mod);
      }
      await tester.pump();
      expect(a.micMuted, isFalse);
      await cmdShiftM(tester);
      expect(a.micMuted, isTrue);
      await _tearDown(tester, a);
    });

    testWidgets('keys off (orb mode, phone): space bar and ⌘⇧M do nothing; the note has no space hint',
        (tester) async {
      final a = await _pump(tester, micKeys: false);
      await space(tester);
      await cmdShiftM(tester);
      expect(a.micMuted, isFalse);

      a.toggleMicMute();
      await tester.pump();
      expect(find.text('Micro silenciado'), findsOneWidget);
      expect(find.textContaining('espacio'), findsNothing);
      await _tearDown(tester, a);
    });

    testWidgets('a click on the middle orb toggles micMuted, as the space bar; around it, nothing', (tester) async {
      final a = await _pump(tester, micKeys: true);
      // The view is 1280×748 above the status bar: the orb is centred there, 0.6 × 748 across.
      const c = Offset(640, 374);
      final r = 0.6 * 748 / 2;
      expect(_orbTap, findsOneWidget);
      await tester.tapAt(c);
      await tester.pump();
      expect(a.micMuted, isTrue);
      expect(a.muted, isFalse);
      expect(_micNote, findsOneWidget);
      await tester.tapAt(c + Offset(r - 12, 0));
      await tester.pump();
      expect(a.micMuted, isFalse);

      // The space bar and the click are the same toggle.
      await space(tester);
      expect(a.micMuted, isTrue);
      await tester.tapAt(c);
      await tester.pump();
      expect(a.micMuted, isFalse);

      // Outside the circle (the corner of its square, the dark background) clicks do nothing.
      for (final p in [c + Offset(r - 8, r - 8), const Offset(60, 60), Offset(c.dx, c.dy + r + 20)]) {
        await tester.tapAt(p);
        await tester.pump();
        expect(a.micMuted, isFalse, reason: '$p');
      }
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('under a view, a click on the corner orb toggles micMuted; the view keeps its taps',
        (tester) async {
      final a = await _pump(tester, micKeys: true);
      expect(a.display.callTool('show', views['show']!), startsWith('ok'));
      await _settle(tester);
      expect(_orbTap, findsOneWidget);
      // The corner orb: 180 across, 12 from the top right corner.
      await tester.tapAt(const Offset(1280 - 12 - 90, 12 + 90));
      await tester.pump();
      expect(a.micMuted, isTrue);
      await tester.tapAt(const Offset(1280 - 12 - 90, 12 + 90));
      await tester.pump();
      expect(a.micMuted, isFalse);
      // The middle of the screen is the view's now, not the orb's.
      await tester.tapAt(const Offset(640, 374));
      await tester.pump();
      expect(a.micMuted, isFalse);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('phone (orbTap, no keys): a tap on the orb or on the note unmutes', (tester) async {
      final a = await _pump(tester, orbTap: true);
      await space(tester);
      expect(a.micMuted, isFalse, reason: 'no keys on the phone');
      expect(_orbTap, findsOneWidget);
      await tester.tap(_orbTap);
      await tester.pump();
      expect(a.micMuted, isTrue);
      expect(find.text('Micro silenciado · toca para activarlo'), findsOneWidget);
      await tester.tap(_micNote);
      await tester.pump();
      expect(a.micMuted, isFalse);
      expect(_micNote, findsNothing);
      a.toggleMicMute();
      await tester.pump();
      await tester.tap(_orbTap);
      await tester.pump();
      expect(a.micMuted, isFalse);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('keys off (orb mode, phone): the orb is not clickable', (tester) async {
      final a = await _pump(tester, micKeys: false);
      expect(_orbTap, findsNothing);
      await tester.tapAt(const Offset(640, 374));
      await tester.pump();
      expect(a.micMuted, isFalse);
      await _tearDown(tester, a);
    });

    testWidgets('narrow window: an icon only; output muted: its own note wins', (tester) async {
      final narrow = await _pump(tester, size: const Size(480, 700), leading: null, micKeys: true);
      narrow.toggleMicMute();
      await tester.pump();
      expect(_micNote, findsOneWidget);
      expect(find.byIcon(Icons.mic_off_rounded), findsOneWidget);
      expect(find.textContaining('Micro silenciado'), findsNothing);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, narrow);

      final wide = await _pump(tester, micKeys: true);
      wide.muted = true;
      wide.toggleMicMute();
      await tester.pump();
      expect(_micNote, findsNothing);
      expect(find.textContaining('Silenciada'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, wide);
    });

    testWidgets(
      'interacting with voice and wake settings buttons does not retain focus; Space mutes without reopening them',
      (tester) async {
        final settings = _FakeSettings();
        addTearDown(settings.dispose);

        final a = await _pump(
          tester,
          micKeys: true,
          actions: [
            WakeSettingsButton(assistant: settings),
            ModelButton(assistant: settings),
            VoiceButton(assistant: settings),
          ],
        );

        bool focusInStatusBar() {
          final ctx = FocusManager.instance.primaryFocus?.context;
          if (ctx == null) return false;
          return ctx.widget is StatusBar || ctx.findAncestorWidgetOfExactType<StatusBar>() != null;
        }

        // 1. Open and select an item from VoiceButton popup menu.
        await tester.tap(find.byTooltip('Voz'));
        await tester.pumpAndSettle();
        expect(find.text('Femenina 1'), findsOneWidget);
        final f2 = find.widgetWithText(CheckedPopupMenuItem<int>, 'Femenina 2');
        await tester.ensureVisible(f2);
        await tester.tap(f2);
        await tester.pumpAndSettle();
        expect(settings.voice, 1);
        expect(focusInStatusBar(), isFalse, reason: 'VoiceButton must not keep keyboard focus');

        // Pressing Space mutes the mic and must NOT reopen the voice popup menu.
        await space(tester);
        await tester.pumpAndSettle();
        expect(a.micMuted, isTrue);
        expect(find.text('Femenina 1'), findsNothing);

        // 2. Open WakeSettingsButton dialog, verify typing Space inside its TextField works,
        // then close it and verify Space toggles mic mute without reopening WakeSettingsDialog.
        await tester.tap(find.byTooltip('Nombre y palabra de activación'));
        await tester.pumpAndSettle();
        expect(find.text('Nombre y palabra de activación'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('wake-name-field')));
        await tester.pump();
        await space(tester);
        expect(a.micMuted, isTrue, reason: 'Space inside dialog EditableText must not toggle mic mute');

        await tester.tap(find.text('Cancelar'));
        await tester.pumpAndSettle();
        expect(find.text('Nombre y palabra de activación'), findsNothing);
        expect(focusInStatusBar(), isFalse, reason: 'WakeSettingsButton must not keep keyboard focus');

        // Tab traversal must skip all status bar action buttons.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(focusInStatusBar(), isFalse);

        // Pressing Space unmutes the mic and must NOT reopen WakeSettingsDialog or VoiceButton.
        await space(tester);
        await tester.pumpAndSettle();
        expect(a.micMuted, isFalse);
        expect(find.text('Nombre y palabra de activación'), findsNothing);
        expect(find.text('Femenina 1'), findsNothing);
        expect(tester.takeException(), isNull);

        await _tearDown(tester, a);
      },
    );

    testWidgets(
      'Space consumes the key event before the focus tree so a focused button outside EditableText is never activated',
      (tester) async {
        var buttonTaps = 0;
        final focusNode = FocusNode(debugLabel: 'stray-button');
        addTearDown(focusNode.dispose);

        final a = await _pump(
          tester,
          micKeys: true,
          board: Align(
            alignment: Alignment.topLeft,
            child: ElevatedButton(
              focusNode: focusNode,
              autofocus: true,
              onPressed: () => buttonTaps++,
              child: const Text('Acción suelta'),
            ),
          ),
        );
        await tester.pump();
        expect(focusNode.hasPrimaryFocus, isTrue);

        // KeyDown + KeyRepeat + KeyUp for Space must toggle mic once and never activate the button.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();

        expect(a.micMuted, isTrue);
        expect(buttonTaps, 0);
        expect(tester.takeException(), isNull);
        await _tearDown(tester, a);
      },
    );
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

  group('blue-mode fingerprint unlock button', () {
    testWidgets('hidden normally, when muted, or when PIN pad is shown; visible below idle orb on desktop and phone',
        (tester) async {
      // Desktop 1280x800
      final desk = await _pump(tester, micKeys: true);
      expect(_confirmOwner, findsNothing);

      desk.foreignVoice = true;
      desk.notifyListeners();
      await tester.pump();
      expect(_confirmOwner, findsOneWidget);
      expect(find.text('Soy yo'), findsOneWidget);
      expect(find.byIcon(Icons.fingerprint), findsOneWidget);

      await tester.tap(_confirmOwner);
      await tester.pump();
      expect(desk.confirmOwnerCalls, 1);
      expect(desk.micMuted, isFalse);
      expect(tester.takeException(), isNull);

      // Hidden when muted or pinPrompt active
      desk.muted = true;
      desk.notifyListeners();
      await tester.pump();
      expect(_confirmOwner, findsNothing);
      desk.muted = false;
      desk.pinPrompt = const PinPrompt(seq: 1);
      desk.notifyListeners();
      await tester.pump();
      expect(_confirmOwner, findsNothing);
      await _tearDown(tester, desk);

      // Phone narrow 360x740 (compactOrb 96, no micKeys)
      final phone = await _pump(tester, size: const Size(360, 740), compactOrb: 96, leading: null);
      phone.foreignVoice = true;
      phone.notifyListeners();
      await tester.pump();
      expect(_confirmOwner, findsOneWidget);
      expect(find.text('Soy yo'), findsOneWidget);
      final btnRect = tester.getRect(_confirmOwner);
      expect(btnRect.left, greaterThanOrEqualTo(0));
      expect(btnRect.right, lessThanOrEqualTo(360));
      expect(btnRect.bottom, lessThanOrEqualTo(740 - StatusBar.height));
      await tester.tap(_confirmOwner);
      await tester.pump();
      expect(phone.confirmOwnerCalls, 1);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, phone);
    });

    testWidgets('shown on corner orb when display is showing on Mac and phone, without toggling micMuted',
        (tester) async {
      final desk = await _pump(tester, micKeys: true);
      expect(desk.display.callTool('show', views['show']!), startsWith('ok'));
      await _settle(tester);
      desk.foreignVoice = true;
      desk.notifyListeners();
      await tester.pump();

      expect(_confirmOwner, findsOneWidget);
      expect(find.text('Soy yo'), findsNothing, reason: 'compact circular icon on corner orb');
      await tester.tap(_confirmOwner);
      await tester.pump();
      expect(desk.confirmOwnerCalls, 1);
      expect(desk.micMuted, isFalse);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, desk);

      // Phone corner orb (compactOrb: 96)
      final phone = await _pump(tester, size: const Size(360, 740), compactOrb: 96, leading: null);
      expect(phone.display.callTool('show', views['show']!), startsWith('ok'));
      await _settle(tester);
      phone.foreignVoice = true;
      phone.notifyListeners();
      await tester.pump();
      expect(_confirmOwner, findsOneWidget);
      final r = tester.getRect(_confirmOwner);
      expect(r.top, greaterThanOrEqualTo(12));
      expect(r.right, lessThanOrEqualTo(360 - 12));
      await tester.tap(_confirmOwner);
      await tester.pump();
      expect(phone.confirmOwnerCalls, 1);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, phone);
    });
  });

  testWidgets('red cancel button appears in blue mode and active listening and invokes cancelListening', (tester) async {
    final a = _FakeAssistant();
    addTearDown(a.dispose);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('es'),
      home: Scaffold(body: ListenableBuilder(listenable: a, builder: (_, _) => MainView(assistant: a))),
    ));
    await tester.pump();
    expect(find.byKey(MainView.cancelListeningKey), findsNothing);

    // Entering blue mode shows both blue "Soy yo" and red "Cancelar" buttons.
    a.foreignVoice = true;
    a.notifyListeners();
    await tester.pump();
    expect(find.byKey(MainView.confirmOwnerKey), findsOneWidget);
    expect(find.byKey(MainView.cancelListeningKey), findsOneWidget);

    await tester.tap(find.byKey(MainView.cancelListeningKey));
    await tester.pump();
    expect(a.cancelListeningCalls, 1);
    expect(a.foreignVoice, isFalse);
    expect(find.byKey(MainView.cancelListeningKey), findsNothing);

    // Active listening/turn without blue mode also shows red cancel button.
    a.canCancel = true;
    a.notifyListeners();
    await tester.pump();
    expect(find.byKey(MainView.confirmOwnerKey), findsNothing);
    expect(find.byKey(MainView.cancelListeningKey), findsOneWidget);

    await tester.tap(find.byKey(MainView.cancelListeningKey));
    await tester.pump();
    expect(a.cancelListeningCalls, 2);
  });

  group('centered proactive proposal cards in MainView', () {
    ProactiveProposal makeProposal(int id, {String project = 'alpha', String? title, String? why}) =>
        ProactiveProposal(
          id: id,
          title: title ?? 'Sugerencia $id',
          project: project,
          why: why ?? 'Motivo breve de la tarea $id para avanzar el proyecto.',
          prompt: 'Ejecuta la tarea $id.',
          status: 'pending',
          createdAt: DateTime(2026, 12, 18, 9, id),
        );

    testWidgets('shows up to 4 centered cards without overlapping project columns or center orb; hides under show',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('minerva-proactive-ui-board');
      final store = Store.memory(tmp.path);
      final projects = Projects('${tmp.path}/projects', home: tmp.path);
      final workers = Workers(store: store, hostTools: const [], projects: projects, notify: (_) {});
      addTearDown(() {
        workers.dispose();
        store.close();
        tmp.deleteSync(recursive: true);
      });
      for (var i = 0; i < 10; i++) {
        File('${tmp.path}/projects/proj-${i.toString().padLeft(2, '0')}/README.md')
          ..createSync(recursive: true)
          ..writeAsStringSync('Estado $i.\n');
      }

      final a = await _pump(
        tester,
        size: const Size(1512, 850),
        micKeys: true,
        board: ProjectsPanel(workers: workers),
      );
      expect(find.byKey(ProactiveProposalsOverlay.trayKey), findsNothing);

      // Push 5 pending proposals: UI caps cleanly at 4.
      a.pendingProposalsNotifier.value = [
        for (var i = 1; i <= 5; i++) makeProposal(i, project: i == 3 ? '' : 'proj-0$i'),
      ];
      await tester.pump();

      expect(find.byKey(ProactiveProposalsOverlay.trayKey), findsOneWidget);
      expect(find.byType(ProactiveProposalCard), findsNWidgets(4));
      expect(find.text('Sugerencia 1'), findsOneWidget);
      expect(find.text('Sugerencia 4'), findsOneWidget);
      expect(find.text('Sugerencia 5'), findsNothing);
      expect(find.text('General'), findsOneWidget);

      // Verify zero overlap with the center orb circle and with the left/right project columns.
      final screen = const Size(1512, 850 - StatusBar.height);
      final layout = OrbLayout.of(screen);
      final orbTop = layout.topRoom;
      final orbBottom = screen.height - layout.topRoom;
      for (var i = 1; i <= 4; i++) {
        final rect = tester.getRect(find.byKey(ProactiveProposalCard.cardKey(i)));
        expect(rect.left, greaterThanOrEqualTo(layout.columnWidth), reason: 'card $i clears left column');
        expect(rect.right, lessThanOrEqualTo(screen.width - layout.columnWidth), reason: 'card $i clears right column');
        final completelyAbove = rect.bottom <= orbTop + 0.5;
        final completelyBelow = rect.top >= orbBottom - 0.5;
        expect(completelyAbove || completelyBelow, isTrue, reason: 'card $i ($rect) must not cover the orb [$orbTop, $orbBottom]');
      }

      // Clicking the center orb still toggles micMuted.
      await tester.tapAt(Offset(screen.width / 2, screen.height / 2));
      await tester.pump();
      expect(a.micMuted, isTrue);

      // Showing a display view hides the proactive tray; tapping Home brings it back.
      expect(a.display.callTool('show', views['show']!), startsWith('ok'));
      await _settle(tester);
      expect(find.byType(ProactiveProposalCard), findsNothing);

      await tester.tap(_home);
      await _settle(tester);
      expect(find.byType(ProactiveProposalCard), findsNWidgets(4));
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('Launch button starts worker and removes card; Dismiss removes without launching (strictly in-app)',
        (tester) async {
      languageSetting.value = 'es';
      final tmp = Directory.systemTemp.createTempSync('minerva-proactive-ui-actions');
      final store = Store.memory(tmp.path);
      final projects = Projects('${tmp.path}/projects', home: tmp.path);
      final todos = Todos(store: store, projects: projects);
      final usage = _FakeUsageSource();
      File('${projects.dir}/alpha/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('# alpha\n');

      final launched = <({String title, String task, String? cwd, String? origin})>[];
      final proactive = TelegramProactive(
        store: store,
        projects: projects,
        todos: todos,
        usage: usage,
        runningWorkersCount: () => 0,
        isAssistantBusy: () => false,
        isEnabled: () => true,
        projectsBoard: ({int limit = 30}) => const [],
        generate: (_, _) async => null,
        startWorker: (title, task, {cwd, origin}) async {
          launched.add((title: title, task: task, cwd: cwd, origin: origin));
          return launched.length;
        },
        clock: () => DateTime(2026, 12, 18, 11, 0),
      );

      final id1 = store.addProactiveProposal(
        title: 'Añadir tests unitarios',
        project: 'alpha',
        why: 'Cubre el flujo de pagos.',
        prompt: 'Escribe tests para pagos.',
        createdAt: 1000,
      );
      final id2 = store.addProactiveProposal(
        title: 'Revisar documentación',
        project: '',
        why: 'Falta documentar el nuevo endpoint.',
        prompt: 'Actualiza docs.',
        createdAt: 1000,
      );

      final a = await _pump(tester, size: const Size(1280, 800), micKeys: true);
      a.pendingProposalsNotifier.value = store.listPendingProactiveProposals();
      final sub = store.proactiveProposalsChanges.listen((items) {
        a.pendingProposalsNotifier.value = items;
      });
      a.onLaunchProposal = (id) async {
        await proactive.launchProposal(id);
      };
      a.onDismissProposal = (id) {
        proactive.dismissProposal(id);
      };
      addTearDown(() async {
        await sub.cancel();
        proactive.dispose();
        usage.dispose();
        store.close();
        tmp.deleteSync(recursive: true);
      });
      await tester.pump();

      expect(find.byType(ProactiveProposalCard), findsNWidgets(2));
      expect(find.text('Añadir tests unitarios'), findsOneWidget);
      expect(find.text('Revisar documentación'), findsOneWidget);

      // Tap Launch on proposal #1 -> starts worker and removes card #1.
      await tester.tap(find.byKey(ProactiveProposalCard.launchKey(id1)));
      await tester.pumpAndSettle();

      expect(launched, hasLength(1));
      expect(launched.single.title, 'Añadir tests unitarios');
      expect(launched.single.cwd, '${projects.dir}/alpha');
      expect(store.proactiveProposalById(id1)!.isLaunched, isTrue);
      expect(find.byKey(ProactiveProposalCard.cardKey(id1)), findsNothing);
      expect(find.byKey(ProactiveProposalCard.cardKey(id2)), findsOneWidget);

      // Tap Dismiss (×) on proposal #2 -> marks dismissed, removes card #2, does NOT launch a worker.
      await tester.tap(find.byKey(ProactiveProposalCard.dismissKey(id2)));
      await tester.pumpAndSettle();

      expect(launched, hasLength(1), reason: 'dismissing must never launch a worker');
      expect(store.proactiveProposalById(id2)!.isDismissed, isTrue);
      expect(find.byType(ProactiveProposalCard), findsNothing);
      expect(find.byKey(ProactiveProposalsOverlay.trayKey), findsNothing, reason: 'idle center restored cleanly');
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('narrow phone viewport renders cards cleanly below the orb with no overflow', (tester) async {
      final a = await _pump(tester, size: const Size(360, 740), orbTap: true, leading: null);
      a.pendingProposalsNotifier.value = [
        for (var i = 1; i <= 4; i++) makeProposal(i, project: 'app'),
      ];
      await tester.pump();

      expect(find.byKey(ProactiveProposalsOverlay.trayKey), findsOneWidget);
      expect(find.byType(ProactiveProposalCard), findsNWidgets(4));

      // Orb remains clickable and above the cards.
      final orbRect = tester.getRect(_orbTap);
      final firstCardRect = tester.getRect(find.byKey(ProactiveProposalCard.cardKey(1)));
      expect(firstCardRect.top, greaterThanOrEqualTo(orbRect.bottom - 0.5));
      await tester.tap(_orbTap);
      await tester.pump();
      expect(a.micMuted, isTrue);

      // Tapping Dismiss on card #1 works smoothly on narrow screen too.
      await tester.tap(find.byKey(ProactiveProposalCard.dismissKey(1)));
      await tester.pump();
      expect(a.dismissedProposals, [1]);
      expect(find.byKey(ProactiveProposalCard.cardKey(1)), findsNothing);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('when reserveTopForWorkers is true, all 4 cards stay below the orb without touching top strip',
        (tester) async {
      final a = await _pump(
        tester,
        size: const Size(1280, 800),
        board: const SizedBox.expand(),
        reserveTopForWorkers: true,
      );
      a.pendingProposalsNotifier.value = [
        for (var i = 1; i <= 4; i++) makeProposal(i, project: 'alpha'),
      ];
      await tester.pump();

      final screen = const Size(1280, 800 - StatusBar.height);
      final layout = OrbLayout.of(screen);
      final orbBottom = screen.height - layout.topRoom;
      for (var i = 1; i <= 4; i++) {
        final rect = tester.getRect(find.byKey(ProactiveProposalCard.cardKey(i)));
        expect(rect.top, greaterThanOrEqualTo(orbBottom - 0.5), reason: 'card $i stays below orb when top is reserved');
      }
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('ProactiveTriggerButton triggers generation on demand, prevents double clicks with spinner, and shows cards',
        (tester) async {
      languageSetting.value = 'es';
      final tmp = Directory.systemTemp.createTempSync('minerva-proactive-trigger-ui');
      final store = Store.memory(tmp.path);
      final projects = Projects('${tmp.path}/projects', home: tmp.path);
      final todos = Todos(store: store, projects: projects);
      final usage = _FakeUsageSource();
      File('${projects.dir}/alpha/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('# alpha\nDemo app.');

      var generateCount = 0;
      final gate = Completer<String?>();
      final proactive = TelegramProactive(
        store: store,
        projects: projects,
        todos: todos,
        usage: usage,
        runningWorkersCount: () => 1,
        isAssistantBusy: () => true,
        isEnabled: () => false,
        projectsBoard: ({int limit = 30}) => [
          ProjectInfo(
            name: 'alpha',
            summary: 'Demo app.',
            status: 'Active',
            modified: DateTime(2026, 12, 18, 3, 30),
          ),
        ],
        generate: (_, _) {
          generateCount++;
          return gate.future;
        },
        startWorker: (_, _, {cwd, origin}) async => 1,
        // Quiet hours (03:30) and recent user message to confirm manual trigger bypasses all gates.
        clock: () => DateTime(2026, 12, 18, 3, 30),
      );
      store.addMessage('user', 'acabo de hablar', ts: DateTime(2026, 12, 18, 3, 29).millisecondsSinceEpoch);

      final a = _FakeAssistant();
      await _pump(
        tester,
        assistant: a,
        size: const Size(1280, 800),
        micKeys: true,
        actions: [
          ProactiveTriggerButton(assistant: a),
        ],
      );
      final sub = store.proactiveProposalsChanges.listen((items) {
        a.pendingProposalsNotifier.value = items;
      });
      void syncGen() => a.generatingProactiveNotifier.value = proactive.isGenerating;
      proactive.generating.addListener(syncGen);
      a.onTriggerProactive = ({String? project}) async {
        await proactive.triggerNow(project: project);
      };
      addTearDown(() async {
        proactive.generating.removeListener(syncGen);
        await sub.cancel();
        proactive.dispose();
        usage.dispose();
        store.close();
        tmp.deleteSync(recursive: true);
      });
      await tester.pump();

      final button = find.byKey(ProactiveTriggerButton.buttonKey);
      expect(button, findsOneWidget);
      expect(find.byKey(ProactiveTriggerButton.spinnerKey), findsNothing);
      expect(find.byType(ProactiveProposalCard), findsNothing);

      // Tap lightbulb -> starts generation immediately and shows spinner.
      await tester.tap(button);
      await tester.pump();
      expect(generateCount, 1);
      expect(a.triggerProactiveCalls, 1);
      expect(find.byKey(ProactiveTriggerButton.spinnerKey), findsOneWidget);
      expect(tester.widget<IconButton>(button).onPressed, isNull);

      // Rapid second tap while generating is ignored (no duplicate LLM call).
      await tester.tap(button, warnIfMissed: false);
      await tester.pump();
      expect(generateCount, 1);
      expect(a.triggerProactiveCalls, 1);

      // Finish generation -> spinner disappears and new centered proposal cards appear.
      gate.complete(jsonEncode([
        {
          'title': 'Añadir test de humo',
          'project': 'alpha',
          'why': 'Valida el flujo principal.',
          'prompt': 'Crea un test de humo para alpha.',
        },
        {
          'title': 'Revisar dependencias',
          'project': '',
          'why': 'Hay actualizaciones pendientes.',
          'prompt': 'Revisa dependencias.',
        },
      ]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(ProactiveTriggerButton.spinnerKey), findsNothing);
      expect(tester.widget<IconButton>(button).onPressed, isNotNull);
      expect(find.byType(ProactiveProposalCard), findsNWidgets(2));
      expect(find.text('Añadir test de humo'), findsOneWidget);
      expect(find.text('Revisar dependencias'), findsOneWidget);

      // Space bar mutes mic and never re-triggers the lightbulb button (ExcludeFocus).
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(a.micMuted, isTrue);
      expect(generateCount, 1);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets(
        'ProjectCard lightbulb in ProjectsPanel triggers project-scoped proposals, shows per-card spinner, and respects Space',
        (tester) async {
      languageSetting.value = 'es';
      final tmp = Directory.systemTemp.createTempSync('minerva-project-proactive-ui');
      final store = Store.memory(tmp.path);
      final projects = Projects('${tmp.path}/projects', home: tmp.path);
      final todos = Todos(store: store, projects: projects);
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: projects,
        notify: (_) {},
      );
      File('${projects.dir}/alpha/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('# alpha\nAlpha doc.');
      store.setProjectStatus(
        'alpha',
        'Alpha status con bastante texto para poder expandir la tarjeta si se pulsa fuera del botón.',
      );
      File('${projects.dir}/beta/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('# beta\nBeta doc.');
      store.setProjectStatus('beta', 'Beta status.');

      final usage = _FakeUsageSource();
      final gate = Completer<String?>();
      final generatedForPrompts = <String>[];
      final proactive = TelegramProactive(
        store: store,
        projects: projects,
        todos: todos,
        usage: usage,
        runningWorkersCount: () => 0,
        isAssistantBusy: () => false,
        isEnabled: () => false,
        projectsBoard: ({int limit = 40}) => workers.projectsBoard(limit: limit),
        generate: (_, userPrompt) {
          generatedForPrompts.add(userPrompt);
          return gate.future;
        },
        startWorker: (_, _, {cwd, origin}) async => 1,
      );

      final a = _FakeAssistant();
      final sub = store.proactiveProposalsChanges.listen((items) {
        a.pendingProposalsNotifier.value = items;
      });
      void syncGen() {
        a.generatingProactiveProjectNotifier.value = proactive.activeGeneratingProject;
        a.generatingProactiveNotifier.value = proactive.isGenerating;
      }

      proactive.generating.addListener(syncGen);
      a.onTriggerProactive = ({String? project}) async {
        await proactive.triggerNow(project: project);
      };

      addTearDown(() async {
        proactive.generating.removeListener(syncGen);
        await sub.cancel();
        proactive.dispose();
        workers.dispose();
        todos.dispose();
        usage.dispose();
        store.close();
        tmp.deleteSync(recursive: true);
      });

      await _pump(
        tester,
        assistant: a,
        size: const Size(1280, 800),
        micKeys: true,
        board: ProjectsPanel(
          workers: workers,
          todos: todos,
          onTriggerProactive: (project) => unawaited(a.triggerProactiveNow(project: project)),
          generatingProactive: a.generatingProactive,
          generatingProactiveProject: a.generatingProactiveProject,
        ),
        actions: [ProactiveTriggerButton(assistant: a)],
      );
      await tester.pump();

      final alphaBtn = find.byKey(ProjectCard.proactiveButtonKey('alpha'));
      final betaBtn = find.byKey(ProjectCard.proactiveButtonKey('beta'));
      expect(alphaBtn, findsOneWidget);
      expect(betaBtn, findsOneWidget);
      expect(find.byKey(ProjectCard.proactiveSpinnerKey('alpha')), findsNothing);
      expect(find.byKey(ProjectCard.proactiveSpinnerKey('beta')), findsNothing);

      // Tap alpha's lightbulb -> triggers scoped generation and shows spinner ONLY on alpha.
      await tester.tap(alphaBtn);
      await tester.pump();
      expect(a.triggerProactiveProjects, ['alpha']);
      expect(generatedForPrompts, hasLength(1));
      expect(generatedForPrompts.single, contains('### alpha'));
      expect(generatedForPrompts.single, isNot(contains('### beta')));
      expect(find.byKey(ProjectCard.proactiveSpinnerKey('alpha')), findsOneWidget);
      expect(find.byKey(ProjectCard.proactiveSpinnerKey('beta')), findsNothing);
      // Status bar also reflects busy/generating state.
      expect(find.byKey(ProactiveTriggerButton.spinnerKey), findsOneWidget);

      // Tapping beta's lightbulb while alpha is generating is ignored.
      await tester.tap(betaBtn);
      await tester.pump();
      expect(a.triggerProactiveProjects, ['alpha']);

      // Complete generation -> spinners clear and alpha's proposal card appears centered.
      gate.complete(jsonEncode([
        {
          'title': 'Pulir alpha',
          'project': 'alpha',
          'why': 'Tarea específica de alpha.',
          'prompt': 'Haz mejoras en alpha.',
        },
      ]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(ProjectCard.proactiveSpinnerKey('alpha')), findsNothing);
      expect(find.byKey(ProactiveTriggerButton.spinnerKey), findsNothing);
      expect(find.byType(ProactiveProposalCard), findsOneWidget);
      expect(find.text('Pulir alpha'), findsOneWidget);

      // Space bar toggles mic mute and does NOT re-trigger the card lightbulb (ExcludeFocus).
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(a.micMuted, isTrue);
      expect(a.triggerProactiveProjects, ['alpha']);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('opening a pending project view from ProjectCard shows real show view with Home & Dismiss buttons in StatusBar',
        (tester) async {
      languageSetting.value = 'es';
      final tmp = Directory.systemTemp.createTempSync('minerva-pv-mainview');
      final store = Store.memory(tmp.path);
      final projects = Projects('${tmp.path}/projects', home: tmp.path);
      final workers = Workers(store: store, hostTools: const [], projects: projects, notify: (_) {});
      File('${projects.dir}/alpha/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('# alpha\nDemo app.');

      final pvId = store.addProjectView(
        project: 'alpha',
        title: 'Informe de release',
        summary: 'Release lista para revisar',
        view: {
          'title': 'Informe de release',
          'subtitle': 'v2.4.0',
          'body': [
            {'type': 'callout', 'tone': 'ok', 'text': 'Todos los checks pasaron.'},
            {'type': 'buttons', 'items': ['Publicar', 'Posponer']},
          ],
        },
      );

      final a = _FakeAssistant();
      a.onOpenProjectView = (id) async {
        final item = store.projectViewById(id);
        if (item != null) {
          a.display.callTool('show', item.view);
        }
      };
      a.onDismissProjectView = (id) {
        store.dismissProjectView(id);
      };
      addTearDown(() {
        workers.dispose();
        store.close();
        tmp.deleteSync(recursive: true);
      });

      await _pump(
        tester,
        assistant: a,
        size: const Size(1280, 800),
        micKeys: true,
        board: ProjectsPanel(
          workers: workers,
          onOpenProjectView: (v) => unawaited(a.openProjectView(v.id)),
          onDismissProjectView: (v) => a.dismissProjectView(v.id),
        ),
      );
      await tester.pumpAndSettle();

      // Compact pending view row visible directly at the bottom of ProjectCard.
      expect(find.text('Release lista para revisar'), findsOneWidget);
      expect(find.byKey(StatusBar.dismissProjectViewKey), findsNothing);

      // Click the pending view row -> opens full Minerva `show` view and shows Home + Dismiss in StatusBar.
      await tester.tap(find.text('Release lista para revisar'));
      await tester.pumpAndSettle();

      expect(a.openedProjectViews, [pvId]);
      expect(find.text('Informe de release'), findsOneWidget);
      expect(find.text('Todos los checks pasaron.'), findsOneWidget);
      expect(find.text('Publicar'), findsOneWidget);
      expect(find.byKey(StatusBar.homeKey), findsOneWidget);
      expect(find.byKey(StatusBar.dismissProjectViewKey), findsOneWidget);

      // Tap Dismiss in StatusBar -> dismisses view, clears display, returns to idle cleanly.
      await tester.tap(find.byKey(StatusBar.dismissProjectViewKey));
      await tester.pumpAndSettle();

      expect(a.dismissedProjectViews, [pvId]);
      expect(store.projectViewById(pvId)!.isDismissed, isTrue);
      expect(a.display.isEmpty, isTrue);
      expect(find.byKey(StatusBar.dismissProjectViewKey), findsNothing);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets('narrow 360px phone MainView fits UsageRings + Home + Dismiss + micMuted + 4 actions with zero overflow',
        (tester) async {
      final a = _FakeAssistant()
        ..micMuted = true
        ..activeProjectViewId = 7;
      a.display.callTool('show', {
        'title': 'Vista móvil',
        'body': [
          {'type': 'text', 'text': 'Contenido en el móvil.'},
        ],
      });

      await _pump(
        tester,
        assistant: a,
        size: const Size(360, 740),
        orbTap: true,
        leading: const SizedBox(width: 108, height: 34),
        actions: [
          ProactiveTriggerButton(assistant: a),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            onPressed: () {},
            icon: const Icon(Icons.folder_outlined),
          ),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            onPressed: () {},
            icon: const Icon(Icons.tune),
          ),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            onPressed: () {},
            icon: const Icon(Icons.more_vert),
          ),
        ],
      );
      await tester.pumpAndSettle();

      expect(find.byKey(StatusBar.homeKey), findsOneWidget);
      expect(find.byKey(StatusBar.dismissProjectViewKey), findsOneWidget);
      expect(find.byKey(ProactiveTriggerButton.buttonKey), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });

    testWidgets(
        'long project_view on macOS scrolls to bottom action buttons with pinned header, subtle scrollbar, and no overflow warning',
        (tester) async {
      languageSetting.value = 'es';
      final tmp = Directory.systemTemp.createTempSync('minerva-pv-scroll-macos');
      final store = Store.memory(tmp.path);
      final projects = Projects('${tmp.path}/projects', home: tmp.path);
      final workers = Workers(store: store, hostTools: const [], projects: projects, notify: (_) {});
      File('${projects.dir}/alpha/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('# alpha\nDemo app.');

      final longView = <String, dynamic>{
        'title': 'Auditoría extensa de arquitectura',
        'subtitle': 'Informe detallado con 24 secciones',
        'body': [
          for (var i = 1; i <= 24; i++)
            {
              'type': 'callout',
              'tone': 'info',
              'title': 'Sección $i',
              'text': 'Detalle técnico extenso de la sección $i para comprobar el scroll vertical completo en macOS.',
            },
          {
            'type': 'buttons',
            'items': ['Aplicar plan final', 'Archivar'],
          },
        ],
      };

      final pvId = store.addProjectView(
        project: 'alpha',
        title: 'Auditoría extensa de arquitectura',
        summary: 'Informe largo listo',
        view: longView,
      );

      final a = _FakeAssistant();
      final events = <String>[];
      final sub = a.display.userEvents.listen(events.add);
      a.onOpenProjectView = (id) async {
        final item = store.projectViewById(id);
        if (item != null) {
          a.display.callTool('show', item.view);
        }
      };
      addTearDown(() async {
        await sub.cancel();
        workers.dispose();
        store.close();
        tmp.deleteSync(recursive: true);
      });

      await _pump(
        tester,
        assistant: a,
        size: const Size(1280, 800),
        micKeys: true,
        board: ProjectsPanel(
          workers: workers,
          onOpenProjectView: (v) => unawaited(a.openProjectView(v.id)),
          onDismissProjectView: (v) => a.dismissProjectView(v.id),
        ),
      );
      await tester.pumpAndSettle();

      // Open the long project view from the ProjectCard row.
      await tester.tap(find.text('Informe largo listo'));
      await tester.pumpAndSettle();

      expect(a.activeProjectViewId, pvId);
      expect(find.byKey(DisplayView.scrollViewKey), findsOneWidget);
      expect(find.byKey(DisplayView.pinnedHeaderKey), findsOneWidget);
      expect(find.byKey(DisplayView.scrollbarKey), findsOneWidget);
      // No bottom fade ShaderMask, no shrinking, no overflow reported.
      expect(find.descendant(of: find.byType(DisplayView), matching: find.byType(ShaderMask)), findsNothing);
      expect(a.display.overflow, 0);
      expect(a.display.fit, 1);
      expect(a.display.getState(), isNot(contains('OVERFLOW:')));

      // DisplayRunner.run does NOT emit an overflow warning while viewing a scrollable project_view.
      final runFuture = DisplayRunner.run(a.display, 'show', longView);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final runOut = await runFuture;
      expect(runOut, startsWith('ok:'));
      expect(runOut, isNot(contains('warning:')));
      await tester.pumpAndSettle();

      final headerBefore = tester.getRect(find.byKey(DisplayView.pinnedHeaderKey));
      final dismissBefore = tester.getRect(find.byKey(StatusBar.dismissProjectViewKey));

      // Scroll all the way down to the bottom action button.
      final scrollableFinder = find.descendant(
        of: find.byKey(DisplayView.scrollViewKey),
        matching: find.byType(Scrollable),
      );
      final scrollState = tester.state<ScrollableState>(scrollableFinder);
      expect(scrollState.position.maxScrollExtent, greaterThan(400));

      await tester.scrollUntilVisible(
        find.text('Aplicar plan final'),
        300,
        scrollable: scrollableFinder,
      );
      await tester.pumpAndSettle();
      expect(scrollState.position.pixels, greaterThan(0));

      // Header stays pinned at top and Home/Dismiss stay accessible in StatusBar.
      expect(tester.getRect(find.byKey(DisplayView.pinnedHeaderKey)).top, closeTo(headerBefore.top, 0.5));
      expect(find.text('Auditoría extensa de arquitectura'), findsOneWidget);
      expect(tester.getRect(find.byKey(StatusBar.dismissProjectViewKey)), dismissBefore);
      expect(find.byKey(StatusBar.homeKey), findsOneWidget);

      // Jump to absolute bottom to verify bottom padding keeps the action button comfortably tappable.
      scrollState.position.jumpTo(scrollState.position.maxScrollExtent);
      await tester.pumpAndSettle();
      final btnRect = tester.getRect(find.text('Aplicar plan final'));
      final barTop = tester.getRect(find.byType(StatusBar)).top;
      expect(btnRect.bottom, lessThan(barTop - 20));

      await tester.tap(find.text('Aplicar plan final'));
      await tester.pumpAndSettle();
      expect(events, ['[display] pressed button 1 "Aplicar plan final" in "Auditoría extensa de arquitectura"']);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('long live show view stays non-scrollable and keeps shrink/overflow reporting intact', (tester) async {
      final a = _FakeAssistant();
      await _pump(tester, assistant: a, size: const Size(1280, 800), micKeys: true);

      final longLiveView = <String, dynamic>{
        'title': 'Vista en directo muy larga',
        'body': [
          for (var i = 1; i <= 24; i++)
            {
              'type': 'callout',
              'tone': 'info',
              'title': 'Bloque $i',
              'text': 'Contenido en directo que no debe hacer scroll en la pantalla principal.',
            },
        ],
      };

      final runFuture = DisplayRunner.run(a.display, 'show', longLiveView);
      for (var i = 0; i < 16; i++) {
        await tester.pump();
      }
      final runOut = await runFuture;
      await tester.pumpAndSettle();

      expect(a.activeProjectViewId, isNull);
      expect(find.byKey(DisplayView.scrollViewKey), findsNothing);
      expect(find.byKey(DisplayView.pinnedHeaderKey), findsNothing);
      expect(find.byKey(DisplayView.scrollbarKey), findsNothing);

      final sv = tester.widget<SingleChildScrollView>(
        find.descendant(of: find.byType(DisplayView), matching: find.byType(SingleChildScrollView)),
      );
      expect(sv.physics, isA<NeverScrollableScrollPhysics>());
      expect(a.display.fit, lessThan(1.0));
      expect(a.display.overflow, greaterThan(0));
      expect(a.display.getState(), contains('OVERFLOW:'));
      expect(runOut, contains('warning: the view does not fit the screen'));

      // Dragging upward does NOT scroll a live view.
      await tester.drag(find.byType(DisplayView), const Offset(0, -400));
      await tester.pumpAndSettle();
      final scrollState = tester.state<ScrollableState>(
        find.descendant(of: find.byType(DisplayView), matching: find.byType(Scrollable)),
      );
      expect(scrollState.position.pixels, 0);
      expect(tester.takeException(), isNull);
      await _tearDown(tester, a);
    });
  });
}
