import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/app/desktop_window.dart';
import 'package:minerva/app/overlay_shell.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/presence/presence.dart';

/// The orb over the other apps: a click mutes the mic only, a double click opens the full view,
/// a right click shows the menu.
void main() {
  setUp(() {
    PresenceView.debugResetProgramCache();
    PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');
  });
  tearDown(() {
    PresenceView.debugProgramLoader = null;
    PresenceView.debugResetProgramCache();
  });

  final orb = find.byType(OverlayOrb);

  Future<({List<String> calls, PresenceSignal presence})> pump(
    WidgetTester tester, {
    bool micMuted = false,
    bool foreignVoice = false,
    bool showCancelListening = false,
  }) async {
    final calls = <String>[];
    final presence = PresenceSignal();
    await tester.pumpWidget(MaterialApp(
      home: Center(
        child: SizedBox.square(
          dimension: 122,
          child: OverlayOrb(
            presence: presence,
            micMuted: micMuted,
            foreignVoice: foreignVoice,
            confirmOwnerTooltip: 'Confirmar con huella',
            onConfirmOwner: () => calls.add('confirm'),
            showCancelListening: showCancelListening,
            cancelListeningTooltip: 'Salir del modo azul y descartar lo escuchado',
            onCancelListening: () => calls.add('cancel'),
            tooltip: 'Clic: silenciar o activar el micro',
            onTap: () => calls.add('tap'),
            onDoubleTap: () => calls.add('double'),
            onMove: (_) => calls.add('move'),
            onDone: () => calls.add('done'),
            onMenu: () => calls.add('menu'),
          ),
        ),
      ),
    ));
    await tester.pump();
    return (calls: calls, presence: presence);
  }

  Future<void> tearDownOrb(WidgetTester tester, PresenceSignal presence) async {
    await tester.pumpWidget(const SizedBox());
    presence.dispose();
  }

  testWidgets('a click toggles the mic (not the full view); a double click opens it; right click: menu',
      (tester) async {
    final o = await pump(tester);
    await tester.tap(orb);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(o.calls, ['tap']);

    o.calls.clear();
    await tester.tap(orb);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(orb);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(o.calls, ['double'], reason: 'a double click opens, it does not mute twice');

    o.calls.clear();
    await tester.tap(orb, buttons: kSecondaryButton);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(o.calls, ['menu']);

    o.calls.clear();
    await tester.drag(orb, const Offset(-40, 30));
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(o.calls, isNot(contains('tap')));
    expect(o.calls, containsAllInOrder(['move', 'done']));
    expect(tester.takeException(), isNull);
    await tearDownOrb(tester, o.presence);
  });

  testWidgets('its tooltip says what each click does; the mic-off badge is amber and lets clicks through',
      (tester) async {
    final o = await pump(tester, micMuted: true);
    expect(find.byTooltip('Clic: silenciar o activar el micro'), findsOneWidget);
    final badge = tester.widget<Icon>(find.byIcon(Icons.mic_off_rounded));
    expect(badge.color, kPresenceMicMutedNote);
    await tester.tap(find.byIcon(Icons.mic_off_rounded), warnIfMissed: false);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(o.calls, ['tap']);
    await tearDownOrb(tester, o.presence);
  });

  testWidgets('the shell (with its own Overlay for the orb tooltip) keeps the app\'s navigator, tooltips and dialogs',
      (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final window = DesktopWindow();
    final assistant = ValueNotifier<Assistant?>(null);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => OverlayShell(window: window, assistant: assistant, child: child!),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: Tooltip(
              message: 'in the panel',
              child: TextButton(
                onPressed: () => showDialog<void>(context: context, builder: (_) => const Text('a dialog')),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    expect(find.text('open'), findsOneWidget);
    expect(find.byTooltip('in the panel'), findsOneWidget);
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('a dialog'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    window.dispose();
    assistant.dispose();
  });

  testWidgets('blue-mode fingerprint button shows only when foreignVoice and fires without triggering mic mute',
      (tester) async {
    final off = await pump(tester, foreignVoice: false);
    expect(find.byKey(OverlayOrb.confirmOwnerKey), findsNothing);
    await tearDownOrb(tester, off.presence);

    final blue = await pump(tester, foreignVoice: true, showCancelListening: true, micMuted: true);
    final fp = find.byKey(OverlayOrb.confirmOwnerKey);
    final mic = find.byIcon(Icons.mic_off_rounded);
    expect(fp, findsOneWidget);
    expect(mic, findsOneWidget);

    final cancelBtn = find.byKey(OverlayOrb.cancelListeningKey);
    expect(cancelBtn, findsOneWidget);

    await tester.tap(fp);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(blue.calls, ['confirm']);

    blue.calls.clear();
    await tester.tap(cancelBtn);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(blue.calls, ['cancel']);

    blue.calls.clear();
    await tester.tap(mic, warnIfMissed: false);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    expect(blue.calls, ['tap']);
    expect(tester.takeException(), isNull);
    await tearDownOrb(tester, blue.presence);
  });

  test('the overlay tooltip text, in Spanish and English', () {
    expect(
      lookupAppLocalizations(const Locale('es')).orbOverlayTooltip('Minerva'),
      'Clic: silenciar o activar el micro · Doble clic: abrir Minerva · Clic derecho: menú',
    );
    expect(
      lookupAppLocalizations(const Locale('en')).orbOverlayTooltip('Atenea'),
      'Click: mute or unmute the mic · Double-click: open Atenea · Right-click: menu',
    );
  });
}
