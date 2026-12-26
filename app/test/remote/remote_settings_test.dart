import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant_ui.dart';
import 'package:minerva/app/pin_pad.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_settings.dart';
import 'package:minerva/voice/biometrics.dart';

Map<String, dynamic> _model(String value, String name, {bool fast = false}) => {
      'value': value,
      'resolvedModel': value == 'opus' ? 'claude-opus-5-5' : 'claude-sonnet-5-5',
      'displayName': name,
      'description': '',
      'supportsEffort': true,
      'supportedEffortLevels': ['low', 'medium', 'high', 'xhigh', 'max'],
      'supportsFastMode': fast,
    };

/// A settings message as the desktop sends it.
Map<String, dynamic> _settings() => {
      't': 'settings',
      'brain': {'model': 'opus', 'effort': 'low', 'fast': false},
      'workers': {'model': 'sonnet', 'effort': 'high', 'fast': false},
      'catalog': {
        'version': '2.1.302',
        'models': [_model('opus', 'Opus 5.5', fast: true), _model('sonnet', 'Sonnet 5.5')],
      },
      'fast_unavailable': null,
      'language': 'es',
    };

void main() {
  tearDown(() {
    languageSetting.value = null;
    assistantNameSetting.value = defaultAssistantName;
  });

  testWidgets('the phone shows the desktop settings on a narrow screen', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage(_settings());
    expect(languageSetting.value, 'es');
    expect(a.workerModel.model, 'sonnet');
    a.handleMessage({
      't': 'usage',
      'providers': [
        {
          'provider': 'claude',
          'read_at': 0,
          'windows': [
            {'kind': 'session', 'used': 40},
          ],
        },
      ],
    });
    expect(a.usage.shown.single.windows.single.leftAt(DateTime.now()), 60);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Ajustes'), findsOneWidget);
    expect(find.text('Claude · Opus 5.5 · Bajo'), findsOneWidget);
    // Name & wake word and voice settings are present; PIN, credentials and webhooks stay internal.
    expect(find.text('Nombre y palabra de activación'), findsOneWidget);
    expect(find.text('Voz'), findsOneWidget);
    expect(find.text('Confirmar que soy yo si duda'), findsNothing);
    expect(find.text('CREDENCIALES'), findsNothing);
    expect(find.text('WEBHOOKS'), findsNothing);

    // The model picker fits the phone too.
    await tester.tap(find.text('Conversación'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Sonnet 5.5'), findsWidgets);
    await tester.tap(find.text('Sonnet 5.5').last);
    await tester.pumpAndSettle();
    expect(a.brainModel.model, 'sonnet');

    await tester.pumpWidget(const SizedBox());
  });

  test("the phone's orb turns blue with the desktop's wake word", () {
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage(_settings());
    a.handleMessage({'t': 'state', 'mode': 'listening', 'wake': true});
    expect(a.wakeActive, isTrue);
    expect(a.presence.wake, isTrue);
    a.handleMessage({'t': 'state', 'mode': 'listening'});
    expect(a.presence.wake, isFalse);
  });

  testWidgets("the phone switches the provider, with each provider's models", (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    final settings = _settings()
      ..['catalogs'] = {
        'claude': _settings()['catalog'],
        'antigravity': {
          'provider': 'antigravity',
          'version': '1.5.16',
          'models': [
            {
              'value': 'gemini-4-neon',
              'displayName': 'Gemini 4 Neon',
              'supportsEffort': true,
              'supportedEffortLevels': ['low', 'medium', 'high'],
            },
            {'value': 'gemini-pro-orchestrator', 'displayName': 'Gemini Pro Orchestrator'},
          ],
        },
      }
      ..['unavailable'] = <String>[];
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage(settings);
    expect(a.catalogFor(BrainProvider.antigravity)!.find('gemini-4-neon')!.efforts, ['low', 'medium', 'high']);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Conversación'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Antigravity'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(a.brainModel.provider, BrainProvider.antigravity);
    expect(a.brainModel.model, 'gemini-4-neon');
    expect(find.text('Gemini Pro Orchestrator'), findsOneWidget);
    expect(find.text('1.5.16 (Antigravity CLI)'), findsOneWidget);
    await tester.tap(find.text('Gemini Pro Orchestrator'));
    await tester.pumpAndSettle();
    expect(a.brainModel.model, 'gemini-pro-orchestrator');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the phone shows each provider, and orders the backups', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    final until = DateTime.now().add(const Duration(hours: 1));
    final settings = _settings()
      ..['catalogs'] = {
        'claude': _settings()['catalog'],
        'codex': {
          'provider': 'codex',
          'version': '0.154.0',
          'models': [
            {
              'value': 'gpt-6-astra',
              'displayName': 'GPT-6 Astra',
              'supportsEffort': true,
              'supportedEffortLevels': ['low', 'medium', 'high', 'ultra'],
              'supportsFastMode': true,
            },
          ],
        },
      }
      ..['unavailable'] = ['antigravity']
      ..['brain_fallbacks'] = [codexBrainModel.toJson()]
      ..['active_brain'] = codexBrainModel.toJson()
      ..['limits'] = {
        'claude': {'until': until.millisecondsSinceEpoch, 'reason': 'usage'},
      };
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage(settings);
    expect(a.brainFallbacks, [codexBrainModel]);
    expect(a.activeBrainModel, codexBrainModel);
    expect(a.providerOut(BrainProvider.claude)?.reason, LimitReason.usage);
    expect(a.providerOut(BrainProvider.codex), isNull);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Conversación'));
    await tester.pumpAndSettle();
    expect(find.text('Claude no está disponible: la conversación sigue con GPT-6 Astra hasta que vuelva.'),
        findsOneWidget);

    await tester.tap(find.text('Respaldos, por orden (1)'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('GPT-6 Astra'), findsOneWidget);
    // Antigravity is not installed: no other provider to add.
    await tester.ensureVisible(find.byTooltip('Quitar'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Quitar'));
    await tester.pumpAndSettle();
    expect(a.brainFallbacks, isEmpty);
    await tester.ensureVisible(find.text('Añadir respaldo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Añadir respaldo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex').last);
    await tester.pumpAndSettle();
    expect(a.brainFallbacks, [codexBrainModel]);

    await tester.tap(find.text('Proveedores'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('Límite de uso hasta las'), findsOneWidget);
    expect(find.text('Listo · En uso: Conversación'), findsOneWidget);
    expect(find.text('No instalado o sin sesión iniciada'), findsOneWidget);
    expect(find.text('Codex CLI 0.154.0'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  for (final (locale, tab) in [('es', 'Ordenador'), ('en', 'Computer')]) {
    testWidgets('the phone sets the computer-use model ($locale)', (tester) async {
      tester.view.physicalSize = const Size(360, 702);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
      final settings = _settings()
        ..['computer'] = defaultComputerModel.toJson()
        ..['computer_fallbacks'] = [claudeComputerModel.toJson()]
        ..['catalogs'] = {
          'claude': _settings()['catalog'],
          'antigravity': {
            'provider': 'antigravity',
            'version': '1.5.20',
            'models': [
              {
                'value': 'gemini-4-hydrogen',
                'displayName': 'Gemini 4 Hydrogen',
                'supportsEffort': true,
                'supportedEffortLevels': ['low', 'medium', 'high'],
              },
            ],
          },
        }
        ..['unavailable'] = <String>[];
      a
        ..handleMessage({'t': 'hello'})
        ..handleMessage(settings);
      expect(a.computerModel, defaultComputerModel);
      expect(a.computerFallbacks, [claudeComputerModel]);

      await tester.pumpWidget(MaterialApp(
        locale: Locale(locale),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: RemoteSettingsPage(assistant: a),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text(tab));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tab));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Gemini 4 Hydrogen'), findsWidgets);
      await tester.tap(find.text('Claude').first);
      await tester.pumpAndSettle();
      expect(a.computerModel.provider, BrainProvider.claude);
      await tester.tap(find.text('Opus 5.5').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(a.computerModel.model, 'opus');
      // The conversation's and the workers' models stay as they were.
      expect(a.brainModel.model, 'opus');
      expect(a.workerModel.model, 'sonnet');

      await tester.pumpWidget(const SizedBox());
    });
  }

  group('confirming the owner\'s voice on the phone', () {
    RemoteAssistant connected() {
      final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
      a
        ..handleMessage({'t': 'hello'})
        ..handleMessage(_settings());
      return a;
    }

    test('the fingerprint first; the PIN pad when it falls back and the desktop has a PIN', () async {
      final a = connected();
      final asked = <String?>[];
      var answer = AuthResult.ok;
      a.authenticate = ({required title, required reason, fallback, required cancel}) async {
        asked.add(fallback);
        return answer;
      };
      expect(await a.confirmResult({'pin': true, 'wrong': false}), {'text': 'ok'});
      expect(asked.single, isNotNull, reason: 'a "use the PIN" button with a PIN');
      answer = AuthResult.cancel;
      expect(await a.confirmResult({'pin': false, 'wrong': false}), {'text': 'cancel'});
      expect(asked.last, isNull);
      answer = AuthResult.failed;
      expect(await a.confirmResult({'pin': true, 'wrong': false}), {'text': 'cancel'});
      // No fingerprint here and no PIN: no way to confirm.
      answer = AuthResult.unavailable;
      expect(await a.confirmResult({'pin': false, 'wrong': false}), {'text': 'none'});

      // The PIN chosen: typed on the pad, checked on the desktop.
      answer = AuthResult.fallback;
      final typed = a.confirmResult({'pin': true, 'wrong': false});
      await Future<void>.delayed(Duration.zero);
      expect(a.pinPrompt, isNotNull);
      expect(a.pinPrompt!.wrong, isFalse);
      a.submitPin('4321');
      expect(await typed, {'text': 'pin', 'pin': '4321'});
      expect(a.pinPrompt, isNull);

      // Wrong: straight to the pad again, no fingerprint.
      final calls = asked.length;
      final retry = a.confirmResult({'pin': true, 'wrong': true});
      await Future<void>.delayed(Duration.zero);
      expect(asked.length, calls);
      expect(a.pinPrompt!.wrong, isTrue);
      a.cancelPin();
      expect(await retry, {'text': 'cancel'});

      // The desktop gave up (it timed out).
      final late = a.confirmResult({'pin': true, 'wrong': true});
      await Future<void>.delayed(Duration.zero);
      a.handleMessage({'t': 'confirm_cancel'});
      expect(await late, {'text': 'cancel'});
      expect(a.pinPrompt, isNull);
    });

    test('the orb shows the voice gauge for each new utterance, not the one from before joining', () {
      final a = connected();
      a.handleMessage({
        't': 'state',
        'mode': 'listening',
        'voice': {'c': 0.9, 'n': 3},
      });
      expect(a.presence.voiceSeq, 0);
      a.handleMessage({
        't': 'state',
        'mode': 'thinking',
        'voice': {'c': 0.9, 'n': 3},
      });
      expect(a.presence.voiceSeq, 0);
      a.handleMessage({
        't': 'state',
        'mode': 'listening',
        'voice': {'c': 0.2, 'n': 4},
      });
      expect(a.presence.voiceSeq, 1);
      expect(a.presence.voiceConfidence, 0.2);
    });

    testWidgets('the PIN pad sends what is typed, and says when it was wrong', (tester) async {
      final typed = <String>[];
      var cancelled = 0;
      Widget pad(PinPrompt p) => MaterialApp(
            locale: const Locale('es'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: Center(child: PinPad(prompt: p, onSubmit: typed.add, onCancel: () => cancelled++))),
          );
      await tester.pumpWidget(pad(const PinPrompt(seq: 1)));
      expect(find.text('PIN incorrecto, prueba otra vez'), findsNothing);
      await tester.enterText(find.byType(TextField), '12ab34');
      await tester.tap(find.text('OK'));
      expect(typed, ['1234']);
      await tester.pumpWidget(pad(const PinPrompt(seq: 2, wrong: true)));
      expect(find.text('PIN incorrecto, prueba otra vez'), findsOneWidget);
      await tester.tap(find.text('Cancelar'));
      expect(cancelled, 1);
    });
  });

  testWidgets('syncs assistant name, wake mode and aliases between desktop settings and phone dialog', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(a.dispose);
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage({
        ..._settings(),
        'assistant_name': 'Trabajo',
        'wake_aliases': ['Traba', 'Travajo'],
        'wake_mode': 'on',
        'recent_heard': ['Trabago', 'Trabajo'],
      });
    expect(a.assistantName, 'Trabajo');
    expect(assistantNameSetting.value, 'Trabajo');
    expect(a.wakeAliases, ['Traba', 'Travajo']);
    expect(a.wakeMode, WakeMode.on);
    expect(a.recentHeard, ['Trabago', 'Trabajo']);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Nombre y palabra de activación'), findsOneWidget);
    expect(find.text('Trabajo · Siempre · 2 alias'), findsOneWidget);

    await tester.tap(find.text('Nombre y palabra de activación'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Trabago'), findsOneWidget);

    await tester.tap(find.text('Trabago'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wake-settings-save')));
    await tester.pumpAndSettle();

    expect(a.wakeAliases, ['Traba', 'Travajo', 'Trabago']);
    expect(find.text('Trabajo · Siempre · 3 alias'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('syncs voice per host on RemoteSettingsPage and sends set{voice}', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, hostId: 'a');
    final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, hostId: 'b', syncGlobalSettings: false);
    addTearDown(() {
      a.dispose();
      b.dispose();
    });
    final sentA = <Map<String, Object?>>[];
    final sentB = <Map<String, Object?>>[];
    a.onSendForTest = sentA.add;
    b.onSendForTest = sentB.add;

    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage({..._settings(), 'voice': 2});
    b
      ..handleMessage({'t': 'hello'})
      ..handleMessage({..._settings(), 'voice': 7});
    expect(a.voice, 2);
    expect(b.voice, 7);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a, title: 'Mac A'),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Voz'), findsOneWidget);
    expect(find.text('Femenina 3'), findsOneWidget);

    await tester.tap(find.text('Femenina 3'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Masculina 1').last);
    await tester.pumpAndSettle();

    expect(a.voice, 5);
    expect(b.voice, 7, reason: 'changing A voice must not affect B voice');
    expect(sentA, [
      {'t': 'set', 'voice': 5},
    ]);
    expect(sentB, isEmpty);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('syncs telegram_proactive switch in RemoteSettingsPage and sends set{telegram_proactive}', (tester) async {
    tester.view.physicalSize = const Size(377, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43);
    addTearDown(a.dispose);
    final sent = <Map<String, Object?>>[];
    a.onSendForTest = sent.add;
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage({..._settings(), 'telegram_proactive': true});
    expect(a.telegramProactive, isTrue);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a),
    ));
    await tester.pumpAndSettle();

    final toggle = find.byKey(RemoteSettingsPage.telegramProactiveSwitchKey);
    await tester.scrollUntilVisible(toggle, 200);
    await tester.pumpAndSettle();
    expect(find.text('Sugerencias proactivas'), findsOneWidget);
    expect(find.textContaining('Telegram'), findsNothing);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(a.telegramProactive, isFalse);
    expect(sent, [
      {'t': 'set', 'telegram_proactive': false},
    ]);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the phone switches to oMLX and picks Muse-Glimmer at 360px without overflow', (tester) async {
    tester.view.physicalSize = const Size(360, 702);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
    addTearDown(a.dispose);
    final settings = _settings()
      ..['catalogs'] = {
        'claude': _settings()['catalog'],
        'omlx': {
          'provider': 'omlx',
          'version': '127.0.0.1:8000',
          'models': [
            {'value': defaultOmlxModelId, 'displayName': defaultOmlxModelId},
          ],
        },
      }
      ..['unavailable'] = <String>['antigravity', 'codex'];
    a
      ..handleMessage({'t': 'hello'})
      ..handleMessage(settings);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteSettingsPage(assistant: a),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Conversación'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('oMLX'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(a.brainModel.provider, BrainProvider.omlx);
    expect(a.brainModel.model, defaultOmlxModelId);
    expect(find.text(defaultOmlxModelId), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}
