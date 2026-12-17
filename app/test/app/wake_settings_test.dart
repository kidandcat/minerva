import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/app/wake_settings.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/main.dart' show VoiceButton;
import 'package:minerva/voice/wake_word.dart';

class _FakeSettings extends ChangeNotifier implements AssistantSettings {
  @override
  String assistantName = defaultAssistantName;

  @override
  List<String> wakeAliases = [...WakeWord.defaultMinervaAliases];

  @override
  WakeMode wakeMode = defaultWakeMode;

  @override
  List<String> recentHeard = const ['Athenaa', 'Minerva'];

  int identityCalls = 0;
  int modeCalls = 0;

  @override
  Future<void> setWakeIdentity({required String name, required List<String> aliases}) async {
    identityCalls++;
    assistantName = WakeWord.normalizeName(name);
    wakeAliases = List.unmodifiable(WakeWord.normalizeAliases(aliases, excludeName: assistantName));
    notifyListeners();
  }

  @override
  void setWakeMode(WakeMode mode) {
    modeCalls++;
    wakeMode = mode;
    notifyListeners();
  }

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

Widget _wrap(Widget child) => MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: Center(child: child)),
    );

void main() {
  testWidgets('desktop button opens dialog, switches name/aliases/mode and updates label', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final s = _FakeSettings();
    addTearDown(s.dispose);

    await tester.pumpWidget(_wrap(WakeSettingsButton(assistant: s)));
    await tester.pumpAndSettle();

    expect(find.text('Minerva'), findsOneWidget);
    await tester.tap(find.text('Minerva'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    expect(find.text('Nombre y palabra de activación'), findsOneWidget);
    expect(find.text('Menerva'), findsOneWidget);

    // Changing from Minerva to a custom name clears Minerva's default aliases automatically.
    await tester.enterText(find.byKey(const ValueKey('wake-name-field')), 'Atenea');
    await tester.pumpAndSettle();
    expect(find.text('Menerva'), findsNothing);
    expect(
      find.text('Sin alias todavía: solo coincidirá el nombre principal (y variantes cercanas).'),
      findsOneWidget,
    );

    // Add comma-separated aliases and tap a recently-heard suggestion chip.
    await tester.enterText(find.byKey(const ValueKey('wake-alias-input')), 'Atena, Athena');
    await tester.tap(find.byKey(const ValueKey('wake-alias-add')));
    await tester.pumpAndSettle();
    expect(find.text('Atena'), findsOneWidget);
    expect(find.text('Athena'), findsOneWidget);

    await tester.tap(find.text('Athenaa'));
    await tester.pumpAndSettle();
    expect(find.text('Athenaa'), findsWidgets);

    // Switch wake mode to Always ("Siempre").
    await tester.tap(find.text('Siempre'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('wake-settings-save')));
    await tester.pumpAndSettle();

    expect(s.wakeMode, WakeMode.on);
    expect(s.assistantName, 'Atenea');
    expect(s.wakeAliases, ['Atena', 'Athena', 'Athenaa']);
    expect(s.identityCalls, 1);
    expect(s.modeCalls, 1);
    expect(find.text('Atenea'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('deleting an alias and restoring Minerva defaults works', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final s = _FakeSettings();
    addTearDown(s.dispose);

    await tester.pumpWidget(_wrap(WakeSettingsDialog(assistant: s)));
    await tester.pumpAndSettle();

    final mChip = find.widgetWithText(InputChip, 'Minero');
    expect(mChip, findsOneWidget);
    await tester.tap(find.descendant(of: mChip, matching: find.byType(Icon)));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InputChip, 'Minero'), findsNothing);

    // Restore defaults button appears when Minerva's list differs from defaults.
    expect(find.text('Restaurar'), findsOneWidget);
    await tester.tap(find.text('Restaurar'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InputChip, 'Minero'), findsOneWidget);
    expect(find.text('Restaurar'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('fits cleanly on narrow phone viewport without overflow', (tester) async {
    tester.view.physicalSize = const Size(360, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final s = _FakeSettings();
    addTearDown(s.dispose);

    await tester.pumpWidget(_wrap(WakeSettingsDialog(assistant: s)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Nombre y palabra de activación'), findsOneWidget);
    expect(find.text('Guardar'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('desktop VoiceButton lists all 10 voices and updates selection', (tester) async {
    expect(validVoice(-1), isNull);
    expect(validVoice(0), 0);
    expect(validVoice(9), 9);
    expect(validVoice(10), isNull);

    final s = _FakeSettings();
    addTearDown(s.dispose);

    await tester.pumpWidget(_wrap(VoiceButton(assistant: s)));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Voz'));
    await tester.pumpAndSettle();
    expect(find.text('Femenina 1'), findsOneWidget);
    expect(find.text('Femenina 2'), findsOneWidget);
    expect(find.text('Masculina 2'), findsOneWidget);
    expect(find.text('Masculina 5'), findsOneWidget);

    final male2 = find.widgetWithText(CheckedPopupMenuItem<int>, 'Masculina 2');
    await tester.ensureVisible(male2);
    await tester.pumpAndSettle();
    await tester.tap(male2);
    await tester.pumpAndSettle();
    expect(s.voice, 6);
    expect(tester.takeException(), isNull);
  });
}
