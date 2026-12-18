import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/phone_hosts.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_multi_view.dart';
import 'package:minerva/remote/remote_settings.dart';

class _TestBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  final _interruptions = StreamController<(bool, bool)>.broadcast();
  @override
  bool isPlaying = false;
  @override
  bool isPaused = false;
  @override
  bool running = true;
  @override
  Stream<Float32List> get mic => _mic.stream;
  @override
  Stream<(Float32List, int)> get output => _out.stream;
  @override
  bool interrupted = false;
  @override
  Stream<void> get idle => _idle.stream;
  @override
  Stream<(bool, bool)> get interruptions => _interruptions.stream;
  @override
  Future<String> start({required int playRate}) async {
    running = true;
    return 'test';
  }
  @override
  Future<void> setMicMuted(bool muted) async {}
  @override
  Future<void> play(Float32List samples) async => isPlaying = true;
  @override
  Future<void> pause() async => isPaused = true;
  @override
  Future<void> resume() async => isPaused = false;
  @override
  Future<void> stop() async {
    final was = isPlaying;
    isPlaying = false;
    isPaused = false;
    if (was) _idle.add(null);
  }
  @override
  Future<void> shutdown() async {
    running = false;
    isPlaying = false;
    isPaused = false;
  }

  Future<void> close() async {
    await _mic.close();
    await _out.close();
    await _idle.close();
    await _interruptions.close();
  }
}

RemoteHostSession _session(String id, String name, AudioFloor floor, {bool ready = true}) {
  final cfg = PhoneHostConfig(id: id, name: name, relay: 'wss://minerva.kidandcat.com', key: id.padRight(43, 'k'));
  final a = RemoteAssistant(relay: cfg.relay, key: cfg.key, floor: floor, hostId: id, syncGlobalSettings: false);
  if (ready) {
    a
      ..handleMessage({'t': 'hello', 'rate': 24000})
      ..handleMessage({'t': 'state', 'mode': 'listening', 'mic_muted': false});
  }
  return RemoteHostSession(config: cfg, assistant: a);
}

Widget _wrap(Widget child, {Locale locale = const Locale('es')}) => MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData.dark(),
      home: Scaffold(body: child),
    );

void main() {
  testWidgets('multi-orb split view shows 2 Minervas, individual mute, solo mic, and speaking/waiting pills',
      (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final s1 = _session('casa', 'Mac Casa', floor);
    final s2 = _session('oficina', 'Mac Oficina', floor);
    final sessions = [s1, s2];
    addTearDown(() async {
      s1.assistant.dispose();
      s2.assistant.dispose();
      floor.dispose();
      await backend.close();
    });

    void soloMic(String id) {
      for (final s in sessions) {
        if (!s.assistant.ready) continue;
        if (s.config.id == id) {
          if (s.assistant.micMuted) s.assistant.toggleMicMute();
        } else {
          if (!s.assistant.micMuted) s.assistant.toggleMicMute();
        }
      }
    }

    await tester.pumpWidget(_wrap(RemoteMultiView(
      sessions: sessions,
      focusedDisplayHostId: null,
      onFocusDisplay: (_) {},
      onOpenHosts: () {},
      onSoloMic: soloMic,
    )));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('Mac Casa'), findsOneWidget);
    expect(find.text('Mac Oficina'), findsOneWidget);
    expect(find.byKey(RemoteMultiView.tileKey('casa')), findsOneWidget);
    expect(find.byKey(RemoteMultiView.tileKey('oficina')), findsOneWidget);

    // Under exclusive mic ownership, Mac Casa connected first (unmuted) and Mac Oficina started muted.
    expect(s1.assistant.micMuted, isFalse);
    expect(s2.assistant.micMuted, isTrue);

    // Tapping Mac Oficina's orb unmutes Mac Oficina (yellow mode) and auto-mutes Mac Casa.
    await tester.tap(find.byKey(RemoteMultiView.orbKey('oficina')));
    await tester.pump();
    expect(s1.assistant.micMuted, isTrue);
    expect(s2.assistant.micMuted, isFalse);
    expect(s2.assistant.wakeActive, isFalse);

    // Solo mic on Mac Casa switches exclusive mic back to Mac Casa and mutes Mac Oficina.
    await tester.tap(find.byKey(RemoteMultiView.soloButtonKey('casa')));
    await tester.pump();
    expect(s1.assistant.micMuted, isFalse);
    expect(s2.assistant.micMuted, isTrue);

    // While Mac Casa holds the audio floor and Mac Oficina queues, status pills reflect Speaking / Waiting.
    s1.assistant.handleVoiceForTest(Float32List(64)..fillRange(0, 64, 0.2));
    s2.assistant.handleVoiceForTest(Float32List(64)..fillRange(0, 64, 0.3));
    await tester.pump();
    expect(find.descendant(of: find.byKey(RemoteMultiView.statusKey('casa')), matching: find.text('Hablando')),
        findsOneWidget);
    expect(find.descendant(of: find.byKey(RemoteMultiView.statusKey('oficina')), matching: find.text('En espera')),
        findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('multi-orb layout fits 3, 4 and 5 Minervas on a narrow phone without overflow', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final all = [for (var i = 1; i <= 5; i++) _session('h$i', 'Mac $i', floor)];
    addTearDown(() async {
      for (final s in all) {
        s.assistant.dispose();
      }
      floor.dispose();
      await backend.close();
    });

    for (final count in [3, 4, 5]) {
      await tester.pumpWidget(_wrap(RemoteMultiView(
        sessions: all.take(count).toList(),
        focusedDisplayHostId: null,
        onFocusDisplay: (_) {},
        onOpenHosts: () {},
        onSoloMic: (_) {},
      )));
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'no layout overflow with $count Minervas');
      expect(find.text('Mac 1'), findsOneWidget);
    }

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('showing a display view identifies its Minerva and lets the user return to all orbs', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final s1 = _session('casa', 'Mac Casa', floor);
    final s2 = _session('oficina', 'Mac Oficina', floor);
    addTearDown(() async {
      s1.assistant.dispose();
      s2.assistant.dispose();
      floor.dispose();
      await backend.close();
    });

    s1.assistant.display.callTool('show', {
      'title': 'Resumen del día',
      'items': [
        {'type': 'text', 'text': 'Todo en orden'},
      ],
    });

    String? focused = 'casa';
    late StateSetter rebuild;
    await tester.pumpWidget(_wrap(StatefulBuilder(
      builder: (context, setState) {
        rebuild = setState;
        return RemoteMultiView(
          sessions: [s1, s2],
          focusedDisplayHostId: focused,
          onFocusDisplay: (id) => rebuild(() => focused = id),
          onOpenHosts: () {},
          onSoloMic: (_) {},
        );
      },
    )));
    await tester.pump();

    expect(find.text('Mac Casa'), findsOneWidget);
    expect(find.text('Resumen del día'), findsOneWidget);
    expect(find.byKey(RemoteMultiView.backToOrbsKey), findsOneWidget);

    // Returning to all orbs keeps the display available via the tile's Open view chip.
    await tester.tap(find.byKey(RemoteMultiView.backToOrbsKey));
    await tester.pump();
    expect(find.byKey(RemoteMultiView.tileKey('casa')), findsOneWidget);
    expect(find.byKey(RemoteMultiView.tileKey('oficina')), findsOneWidget);
    expect(find.byKey(RemoteMultiView.openViewKey('casa')), findsOneWidget);

    // Tapping Open view returns straight back to Mac Casa's display.
    await tester.tap(find.byKey(RemoteMultiView.openViewKey('casa')));
    await tester.pump();
    expect(find.text('Resumen del día'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('unified Limits page shows one section per Minerva', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final s1 = _session('casa', 'Mac Casa', floor);
    final s2 = _session('oficina', 'Mac Oficina', floor);
    addTearDown(() async {
      s1.assistant.dispose();
      s2.assistant.dispose();
      floor.dispose();
      await backend.close();
    });

    s1.assistant.handleMessage({
      't': 'usage',
      'providers': [
        {
          'provider': 'claude',
          'read_at': 0,
          'windows': [
            {'kind': 'session', 'used': 20},
          ],
        },
      ],
    });

    await tester.pumpWidget(_wrap(RemoteMultiUsagePage(sessions: [s1, s2])));
    await tester.pump();
    expect(find.text('Mac Casa'), findsOneWidget);
    expect(find.text('Mac Oficina'), findsOneWidget);
    expect(find.text('Claude'), findsOneWidget);
    expect(find.text('Todavía no hay datos de límites.'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('each Minerva tile opens its own Projects page and bottom bar has no global Projects button',
      (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final s1 = _session('casa', 'Mac Casa', floor);
    final s2 = _session('oficina', 'Mac Oficina', floor);
    addTearDown(() async {
      s1.assistant.dispose();
      s2.assistant.dispose();
      floor.dispose();
      await backend.close();
    });

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    s1.assistant.handleMessage({
      't': 'projects',
      'projects': [
        {
          'name': 'casa-app',
          'summary': 'Idle project',
          'modified': nowMs,
        },
      ],
      'workers': <Object>[],
    });
    s2.assistant.handleMessage({
      't': 'projects',
      'projects': [
        {
          'name': 'minerva',
          'summary': 'Voice assistant',
          'modified': nowMs,
          'running': [
            {'id': 7, 'title': 'Build APK', 'status': 'running', 'started': nowMs - 3000},
          ],
        },
      ],
      'workers': <Object>[],
    });

    await tester.pumpWidget(_wrap(RemoteMultiView(
      sessions: [s1, s2],
      focusedDisplayHostId: null,
      onFocusDisplay: (_) {},
      onOpenHosts: () {},
      onSoloMic: (_) {},
    )));
    await tester.pump();

    expect(tester.takeException(), isNull);
    // Bottom bar keeps Limits and Hosts, with no global Projects button.
    expect(find.byKey(RemoteMultiView.limitsButtonKey), findsOneWidget);
    expect(find.byKey(RemoteMultiView.hostsButtonKey), findsOneWidget);
    expect(find.text('Proyectos y workers'), findsNothing);

    // Every Minerva tile has its own Projects button, even when 0 workers are running.
    final casaBtn = find.byKey(RemoteMultiView.hostProjectsButtonKey('casa'));
    final oficinaBtn = find.byKey(RemoteMultiView.hostProjectsButtonKey('oficina'));
    expect(casaBtn, findsOneWidget);
    expect(oficinaBtn, findsOneWidget);

    // Mac Oficina's tile button shows its running worker badge (1).
    expect(find.descendant(of: oficinaBtn, matching: find.text('1')), findsOneWidget);

    // Tapping Mac Casa's tile button opens Mac Casa's RemoteProjectsPage directly.
    await tester.tap(casaBtn);
    await tester.pumpAndSettle();
    expect(find.text('Proyectos y workers · Mac Casa'), findsOneWidget);
    expect(find.text('casa-app'), findsOneWidget);
    expect(find.text('minerva'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('RemoteHostsPage lists hosts and supports renaming and removing', (tester) async {
    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final sessions = [
      _session('casa', 'Mac Casa', floor),
      _session('oficina', 'Mac Oficina', floor),
    ];
    final version = ValueNotifier<int>(0);
    addTearDown(() async {
      for (final s in sessions) {
        s.assistant.dispose();
      }
      version.dispose();
      floor.dispose();
      await backend.close();
    });

    await tester.pumpWidget(_wrap(RemoteHostsPage(
      sessionsListenable: version,
      getSessions: () => List.unmodifiable(sessions),
      onAddByQr: () {},
      onAddByLink: (link, {String? name}) async => true,
      onRename: (id, name) async {
        final s = sessions.firstWhere((e) => e.config.id == id);
        s.config = s.config.copyWith(name: name);
        version.value++;
      },
      onRemove: (id) async {
        sessions.removeWhere((e) => e.config.id == id);
        version.value++;
      },
    )));
    await tester.pump();

    expect(find.text('Mac Casa'), findsOneWidget);
    expect(find.text('Mac Oficina'), findsOneWidget);

    // Rename Mac Casa -> Estudio.
    await tester.tap(find.byKey(const ValueKey('host-edit-casa')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Estudio');
    await tester.tap(find.text('Guardar'));
    await tester.pumpAndSettle();
    expect(find.text('Estudio'), findsOneWidget);

    // Remove Mac Oficina after confirming.
    await tester.tap(find.byKey(const ValueKey('host-remove-oficina')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Eliminar'));
    await tester.pumpAndSettle();
    expect(find.text('Mac Oficina'), findsNothing);
    expect(sessions, hasLength(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('RemoteHostsPage and RemoteSettingsPage allow selecting the primary Minerva', (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    final sessions = [
      _session('casa', 'Mac Casa', floor),
      _session('oficina', 'Mac Oficina', floor),
    ];
    final version = ValueNotifier<int>(0);
    addTearDown(() async {
      for (final s in sessions) {
        s.assistant.dispose();
      }
      version.dispose();
      floor.dispose();
      await backend.close();
    });

    Future<void> setPrimary(String id) async {
      for (final s in sessions) {
        s.config = s.config.copyWith(primary: s.config.id == id);
      }
      version.value++;
    }

    await tester.pumpWidget(_wrap(RemoteHostsPage(
      sessionsListenable: version,
      getSessions: () => List.unmodifiable(sessions),
      onAddByQr: () {},
      onAddByLink: (link, {String? name}) async => true,
      onRename: (id, name) async {},
      onRemove: (id) async {},
      onSetPrimary: setPrimary,
    )));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // By default, first paired host (Mac Casa) shows the Primary badge and filled star.
    expect(find.byKey(RemoteHostsPage.primaryBadgeKey('casa')), findsOneWidget);
    expect(find.byKey(RemoteHostsPage.primaryBadgeKey('oficina')), findsNothing);
    expect(
      find.descendant(of: find.byKey(RemoteHostsPage.primaryButtonKey('casa')), matching: find.byIcon(Icons.star_rounded)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(RemoteHostsPage.primaryButtonKey('oficina')),
        matching: find.byIcon(Icons.star_outline_rounded),
      ),
      findsOneWidget,
    );

    // Tapping Mac Oficina's star marks it as primary and updates badge + stars immediately.
    await tester.tap(find.byKey(RemoteHostsPage.primaryButtonKey('oficina')));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(sessions[0].config.primary, isFalse);
    expect(sessions[1].config.primary, isTrue);
    expect(find.byKey(RemoteHostsPage.primaryBadgeKey('casa')), findsNothing);
    expect(find.byKey(RemoteHostsPage.primaryBadgeKey('oficina')), findsOneWidget);
    expect(
      find.descendant(of: find.byKey(RemoteHostsPage.primaryButtonKey('oficina')), matching: find.byIcon(Icons.star_rounded)),
      findsOneWidget,
    );

    // Opening Mac Casa's Settings lets the user switch primary back to Mac Casa directly from Settings.
    await tester.tap(find.byIcon(Icons.tune).first);
    await tester.pumpAndSettle();
    expect(find.byKey(RemoteSettingsPage.primaryHostTileKey), findsOneWidget);
    expect(find.text('Toca para usar esta Minerva en el asistente de Android'), findsOneWidget);

    await tester.tap(find.byKey(RemoteSettingsPage.primaryHostTileKey));
    await tester.pump();
    expect(sessions[0].config.primary, isTrue);
    expect(sessions[1].config.primary, isFalse);
    expect(find.text('Elegida para el asistente de Android'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}
