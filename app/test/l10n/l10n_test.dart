import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/brain/system_prompt.dart';
import 'package:minerva/display/theme.dart';
import 'package:minerva/l10n/l10n.dart';

void main() {
  group('resolveLocale', () {
    test('picks the first OS language the app has', () {
      expect(resolveLocale(const [Locale('es', 'ES')]), const Locale('es'));
      expect(resolveLocale(const [Locale('en', 'GB'), Locale('es')]), const Locale('en'));
      expect(resolveLocale(const [Locale('fr', 'FR'), Locale('es', 'MX')]), const Locale('es'));
    });

    test('falls back to English', () {
      expect(resolveLocale(const [Locale('fr', 'FR'), Locale('de')]), const Locale('en'));
      expect(resolveLocale(const []), const Locale('en'));
      expect(resolveLocale(null), const Locale('en'));
    });
  });

  test('the voice speaks the OS language when it can, else English', () {
    expect(speechLanguageOf(const [Locale('es', 'ES')]), 'es');
    expect(speechLanguageOf(const [Locale('fr', 'FR'), Locale('es')]), 'fr');
    expect(speechLanguageOf(const [Locale('zh', 'CN')]), 'en');
    expect(speechLanguageOf(const []), 'en');
  });

  test('the brain is told the language and the reminder phrase', () {
    final es = languagePromptSection('es', lookupAppLocalizations(const Locale('es')));
    expect(es, contains('language is Spanish: the voice reads your replies as Spanish. Reply in Spanish'));
    expect(es, contains('set_language'));
    expect(es, contains('"Te recuerdo"'));
    final en = languagePromptSection('en', lookupAppLocalizations(const Locale('en')));
    expect(en, contains("Minerva's language is English"));
    expect(en, contains('"Just a reminder"'));
    expect(systemPrompt, isNot(contains('Spanish')));

    final customLang = languagePromptSection(
      'es',
      lookupAppLocalizations(const Locale('es')),
      assistantName: 'Atenea',
    );
    expect(customLang, contains("Atenea's language is Spanish"));

    final device = HostPlatform.deviceLabel();
    final defaultBuilt = buildSystemPrompt([en]);
    expect(defaultBuilt, startsWith("You are Minerva, a voice assistant on the user's $device."));
    expect(defaultBuilt, isNot(contains('configured by the user in this Minerva instance')));

    final customBuilt = buildSystemPrompt([customLang], assistantName: 'Atenea');
    expect(customBuilt, startsWith("You are Atenea, a voice assistant on the user's $device (running in the Minerva app)."));

    expect(buildSystemPrompt([en], os: HostOs.macos), startsWith("You are Minerva, a voice assistant on the user's Mac."));
    expect(buildSystemPrompt([en], os: HostOs.linux), startsWith("You are Minerva, a voice assistant on the user's Linux PC."));
    expect(buildSystemPrompt([en], os: HostOs.windows), startsWith("You are Minerva, a voice assistant on the user's Windows PC."));
    expect(customBuilt, contains('Your name and wake word is Atenea'));
    expect(customBuilt, contains('minerva_window'));
  });

  test('strings outside widgets follow the OS language', () {
    addTearDown(() => debugOsLocales = null);
    debugOsLocales = const [Locale('es', 'ES')];
    expect(strings.activityThinking, 'Pensando…');
    expect(DisplayStrings.submit, 'Enviar');
    expect(strings.vaultFormTitle('github'), 'Credencial: github');
    debugOsLocales = const [Locale('ja', 'JP')];
    expect(strings.activityThinking, 'Thinking…');
    expect(speechLanguage, 'ja');
  });

  testWidgets('the UI is in the OS language, English by default', (tester) async {
    Widget app() => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          localeListResolutionCallback: (locales, _) => resolveLocale(locales),
          home: Builder(builder: (context) => Text(AppLocalizations.of(context).backgroundJobs(2))),
        );
    tester.platformDispatcher.localesTestValue = const [Locale('pt', 'BR')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await tester.pumpWidget(app());
    expect(find.text('2 workers working'), findsOneWidget);

    tester.platformDispatcher.localesTestValue = const [Locale('es', 'ES')];
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('2 workers trabajando'), findsOneWidget);
  });

  test('the language setting overrides the OS language, and null follows it again', () {
    addTearDown(() {
      debugOsLocales = null;
      languageSetting.value = null;
    });
    debugOsLocales = const [Locale('en', 'US'), Locale('es', 'ES')];
    expect(appLocale, const Locale('en'));
    expect(speechLanguage, 'en');
    languageSetting.value = 'es';
    expect(appLocale, const Locale('es'));
    expect(speechLanguage, 'es');
    expect(strings.cancel, 'Cancelar');
    languageSetting.value = null;
    expect(appLocale, const Locale('en'));
    expect(strings.cancel, 'Cancel');
  });

  test('only languages the UI has are accepted', () {
    expect(languageChoices, containsAll(['en', 'es']));
    expect(validLanguage('es'), 'es');
    expect(validLanguage('fr'), isNull);
    expect(validLanguage(null), isNull);
    for (final c in languageChoices) {
      expect(languageNames[c], isNotNull, reason: c);
    }
  });
}
