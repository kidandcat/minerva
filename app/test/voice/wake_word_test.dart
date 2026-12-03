import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/wake_word.dart';

void main() {
  group('strip', () {
    test('takes what follows the wake word', () {
      expect(WakeWord.strip('Minerva, ¿qué hora es?'), '¿qué hora es?');
      expect(WakeWord.strip('minerva pon música'), 'pon música');
      expect(WakeWord.strip('MINERVA. Apaga la luz.'), 'Apaga la luz.');
      expect(WakeWord.strip('Minerva: ¡para!'), '¡para!');
    });

    test('accepts common mis-hearings and a greeting before it', () {
      for (final said in [
        'Mi nerva, qué tiempo hace',
        'Minerba, qué tiempo hace',
        'Menerva qué tiempo hace',
        'Minelva, qué tiempo hace',
        'Miner va, qué tiempo hace',
        'Mi ner va, qué tiempo hace',
        'Minera, qué tiempo hace',
        'Oye Minerva, qué tiempo hace',
        'oye, minerva, qué tiempo hace',
        'Hey Minerva qué tiempo hace',
        'Hola, Minerva. Qué tiempo hace',
        'Eh Minerva, qué tiempo hace',
        'Y minerva qué tiempo hace',
        'Vale, pues Minerva, qué tiempo hace',
        '¿Minerva, qué tiempo hace',
        '  "Minerva" qué tiempo hace',
        '¡Mínerva! qué tiempo hace',
        '— Minerva… qué tiempo hace',
      ]) {
        expect(WakeWord.strip(said)?.toLowerCase(), startsWith('qué tiempo hace'), reason: said);
      }
    });

    // What Parakeet v3 (int8, as Minerva runs it) wrote for "Minerva, …" from the logs and from
    // Spanish voices (Mónica, Paulina, Eddy, Flo) at two speeds, with and without the start cut.
    test('accepts what Parakeet really writes for the name', () {
      final heard = {
        'Vale, mi merda, apunta esto.': 'apunta esto.',
        'Mi Nerva, apaga la luz.': 'apaga la luz.',
        '¿Merva, me recibes?': 'me recibes?',
        'Me nerva, ¿me escuchas?': '¿me escuchas?',
        'Menerba, ¿qué hora es?': '¿qué hora es?',
        '¿Nerva, qué hora es?': 'qué hora es?',
        'Nerva, ¿me recibes?': '¿me recibes?',
        'Oye me nerva, o música.': 'o música.',
        'Y mi nerva, pon música.': 'pon música.',
        'Oye mi nerva, con música.': 'con música.',
        'Mi nerva, me recibes.': 'me recibes.',
        '¿Minerva? ¿Qué hice?': '¿Qué hice?',
        'Minerva, we receives?': 'we receives?',
        'Minerva, hola.': 'hola.',
        'Nerba. Pon música': 'Pon música',
      };
      heard.forEach((said, rest) => expect(WakeWord.strip(said), rest, reason: said));
      for (final alone in ['Minerva.', 'Me nerva.', 'Nerva.', 'Nerba.', 'Menerba', '¿Merva?']) {
        expect(WakeWord.strip(alone), '', reason: alone);
      }
    });

    test('the wake word alone leaves nothing', () {
      expect(WakeWord.strip('Minerva'), '');
      expect(WakeWord.strip('Minerva.'), '');
      expect(WakeWord.strip('¿Minerva?'), '');
      expect(WakeWord.strip('Oye, Minerva…'), '');
      expect(WakeWord.strip('Hola Minerva'), '');
      expect(WakeWord.strip('Hello, Minerva.'), '');
      expect(WakeWord.strip('Hello, Mine.'), '');
    });

    test('"Minerva" alone heard as English by Parakeet counts, but only when that is all', () {
      for (final alone in ['Me never.', 'Mine of.', 'Minerve.', 'Mi never', 'Me nerve.']) {
        expect(WakeWord.strip(alone), '', reason: alone);
      }
      expect(WakeWord.strip('Me never said that'), isNull);
      expect(WakeWord.strip('I mean, mine of course'), isNull);
      expect(WakeWord.strip('May I.'), isNull);
    });

    // Real tries at the name by two speakers, said alone (~0.6-1.3 s), that
    // Parakeet wrote as Finnish or English and the wake word ignored; plus "minero" from before.
    test('the name alone, however Parakeet spells it', () {
      for (final alone in [
        'Minierba.',
        'Meneer vaan.',
        'Mine er vaan.',
        'Mine vaan.',
        'Niin, va.',
        'Mir vahaa?',
        'minero',
        'Minero.',
        'Minnetä va.',
        'Mine vähän.',
        'Niin ed.',
        'Minima.',
        'Mine.',
        'Men.',
        'Me erva?',
        'Oye, mine vaan.',
        'Vale, niin va.',
      ]) {
        expect(WakeWord.strip(alone), '', reason: alone);
      }
    });

    test('the same spellings before an order', () {
      final heard = {
        'Minierba, apaga la luz.': 'apaga la luz.',
        'Minero, ¿qué hora es?': '¿qué hora es?',
        'Meneer vaan, apaga la luz.': 'apaga la luz.',
        'Mine er vaan, apaga la luz.': 'apaga la luz.',
        'Mine vaan, apaga la luz.': 'apaga la luz.',
        'Mir vahaa, apaga la luz.': 'apaga la luz.',
        'Minerve, apaga la luz.': 'apaga la luz.',
        'Oye meneer vaan, pon música.': 'pon música.',
      };
      heard.forEach((said, rest) => expect(WakeWord.strip(said), rest, reason: said));
    });

    test('short utterances that do not sound like the name', () {
      for (final said in [
        'Mira.',
        'Mañana.',
        'Mano.',
        'Mm.',
        'Mi.',
        'No.',
        'Ni idea.',
        'Nunca.',
        'Need.',
        'Mineral.',
        'Mientras tanto.',
        'Dile a mi novia.',
        'Me has oído.',
        'Marta.',
        'Peter.',
        'It\'s better.',
      ]) {
        expect(WakeWord.strip(said), isNull, reason: said);
      }
    });

    test('other utterances are not for Minerva', () {
      for (final said in [
        '',
        'qué tiempo hace',
        'le dije a Minerva que no',
        'mi nueva casa es grande',
        'Minervas hay muchas',
        'oye, ¿vienes a comer?',
        'mineral',
        'Mi novia viene luego',
        'Mierda, se me ha olvidado',
        'Me enerva que llegue tarde',
        'La hierba está alta',
        'La minería de datos',
        'Mi nena viene luego',
        'Mi perra ladra mucho',
        'Mi nevera está vacía',
        'Me alegra verte',
        'Mira esto',
        'Marta viene a cenar',
        'Menorca en verano',
        'La moneda de un euro',
        'Mi nervio ciático',
        // Dropped in wake word mode on 2026-11-28 (the phone): none says the name.
        'passado.',
        'Me recibes.',
        'Pero mira porque la anterior no ha funcionado.',
        'Need.',
        'La de antes no ha funcionado.',
        'Me to a',
        'May I.',
        // The name, but not near the start.
        'Vale, otra mini mejora para mi Nerva.',
        'Vale, mientras tanto, eh, tengo el APK con las últimas funcionalidades de mi merda.',
      ]) {
        expect(WakeWord.strip(said), isNull, reason: said);
      }
    });
  });

  group('take', () {
    final t0 = DateTime(2026, 11, 28, 10);

    test('only what begins with the wake word', () {
      final w = WakeWord();
      expect(w.take('Minerva, apaga la luz', t0), 'apaga la luz');
      expect(w.take('apaga la luz', t0), isNull);
    });

    test('after the wake word alone the next utterance is for Minerva, within the window', () {
      final w = WakeWord();
      expect(w.take('Minerva', t0), '');
      expect(w.take('apaga la luz', t0.add(const Duration(seconds: 7))), 'apaga la luz');
      // Only that one.
      expect(w.take('y la de la cocina', t0.add(const Duration(seconds: 9))), isNull);

      expect(w.take('Oye Minerva', t0), '');
      expect(w.take('apaga la luz', t0.add(const Duration(seconds: 9))), isNull);

      expect(w.take('Mine vaan.', t0), '');
      expect(w.take('apaga la luz', t0.add(const Duration(seconds: 3))), 'apaga la luz');

      expect(w.take('Minerva.', t0), '');
      w.reset();
      expect(w.take('apaga la luz', t0.add(const Duration(seconds: 1))), isNull);
    });

    test('empty or punctuation-only transcripts do not disarm a pending wake word', () {
      final w = WakeWord();
      expect(w.take('Minerva', t0), '');
      expect(w.take('', t0.add(const Duration(seconds: 1))), isNull);
      expect(w.take('   ', t0.add(const Duration(seconds: 2))), isNull);
      expect(w.take('...', t0.add(const Duration(seconds: 3))), isNull);
      expect(w.take('apaga la luz', t0.add(const Duration(seconds: 4))), 'apaga la luz');
      expect(w.take('y cierra la persiana', t0.add(const Duration(seconds: 5))), isNull);
    });

    test('long follow-up utterances are judged by speechStart, not STT completion time', () {
      final w = WakeWord();
      expect(w.take('Minerva', t0), '');
      // User starts speaking 2 s after "Minerva" and talks for 11 s (STT finishes at t0 + 13 s).
      expect(
        w.take(
          'pon agentes en segundo plano para revisar todo el proyecto',
          t0.add(const Duration(seconds: 13)),
          speechStart: t0.add(const Duration(seconds: 2)),
        ),
        'pon agentes en segundo plano para revisar todo el proyecto',
      );

      // Utterance that actually started after the 8 s window is rejected.
      expect(w.take('Minerva', t0), '');
      expect(
        w.take(
          'apaga la luz',
          t0.add(const Duration(seconds: 10)),
          speechStart: t0.add(const Duration(seconds: 9)),
        ),
        isNull,
      );
    });
  });

  group('interrupts', () {
    test('without the wake word mode, any speech while busy', () {
      expect(WakeWord.interrupts(wakeActive: false, busy: true, speaking: true), isTrue);
      expect(WakeWord.interrupts(wakeActive: false, busy: true, speaking: false), isTrue);
      expect(WakeWord.interrupts(wakeActive: false, busy: false, speaking: false), isFalse);
    });

    test('with it, anyone talking over her voice stops it, no wake word needed', () {
      expect(WakeWord.interrupts(wakeActive: true, busy: true, speaking: true), isTrue);
    });

    test('with it, speech while she only thinks does not cancel the question', () {
      expect(WakeWord.interrupts(wakeActive: true, busy: true, speaking: false), isFalse);
      expect(WakeWord.interrupts(wakeActive: true, busy: false, speaking: false), isFalse);
    });
  });

  group('configurable name and aliases', () {
    final t0 = DateTime(2026, 12, 3, 10);

    test('matches custom names alone and before orders, and ignores Minerva', () {
      for (final (name, said, expected) in [
        ('Atenea', 'Atenea, ¿qué hora es?', '¿qué hora es?'),
        ('Atenea', 'Oye Atenea, pon música', 'pon música'),
        ('Atenea', 'Atenea.', ''),
        ('Jarvis', 'Hey Jarvis, check the logs', 'check the logs'),
        ('Jarvis', 'Jarvi, check the logs', 'check the logs'),
        ('Nova', 'Nova, dime', 'dime'),
        ('Nova', 'Noba, dime', 'dime'),
        ('Nova', 'Oye Nova, dime', 'dime'),
        ('Hey Work', 'Hey Work, open mail', 'open mail'),
        ('Hey Work', 'Hey Work!', ''),
      ]) {
        expect(WakeWord.strip(said, name: name), expected, reason: '$name <- $said');
      }

      for (final said in [
        'Minerva, ¿qué hora es?',
        'Mi nerva, apaga la luz',
        'Meneer vaan.',
        'Mine.',
        'Ateneas hay muchas',
      ]) {
        expect(WakeWord.strip(said, name: 'Atenea'), isNull, reason: said);
      }
    });

    test('short custom names reject 1-edit false positives', () {
      expect(WakeWord.strip('Nota esto', name: 'Nova'), isNull);
      expect(WakeWord.strip('No va bien', name: 'Nova'), isNull);
    });

    test('matches configured single-word and multi-word aliases', () {
      const aliases = ['Atena', 'Athena', 'Tenea', 'A tener', 'Mi jefa'];
      expect(WakeWord.strip('Atena, dime la hora', name: 'Atenea', aliases: aliases), 'dime la hora');
      expect(WakeWord.strip('Oye Athena!', name: 'Atenea', aliases: aliases), '');
      expect(WakeWord.strip('Tenea pon música', name: 'Atenea', aliases: aliases), 'pon música');
      expect(WakeWord.strip('A tener, apunta esto', name: 'Atenea', aliases: aliases), 'apunta esto');
      expect(WakeWord.strip('Vale, mi jefa, llama a Ana', name: 'Atenea', aliases: aliases), 'llama a Ana');
      expect(WakeWord.strip('Atená.', name: 'Atenea', aliases: aliases), '');
    });

    test('customizing Minerva aliases overrides defaults cleanly', () {
      final withoutMinero = WakeWord.defaultMinervaAliases.where((a) => a != 'Minero').toList();
      expect(WakeWord.strip('Minero, ¿qué hora es?', name: 'Minerva', aliases: withoutMinero), isNull);
      expect(WakeWord.strip('Menerva, ¿qué hora es?', name: 'Minerva', aliases: withoutMinero), '¿qué hora es?');

      // Empty alias list disables _heardAlone while keeping exact/1-edit Minerva matching.
      expect(WakeWord.strip('Mine.', name: 'Minerva', aliases: const []), isNull);
      expect(WakeWord.strip('Minerva, hola', name: 'Minerva', aliases: const []), 'hola');
    });

    test('configure updates live take() matching and resets pending arming', () {
      final w = WakeWord(name: 'Atenea', aliases: ['Atena']);
      expect(w.take('Atenea', t0), '');
      expect(w.take('pon música', t0.add(const Duration(seconds: 2))), 'pon música');
      expect(w.take('Minerva, pon música', t0.add(const Duration(seconds: 3))), isNull);

      // Pending arming resets when reconfigured.
      expect(w.take('Atena', t0.add(const Duration(seconds: 4))), '');
      w.configure(name: 'Jarvis', aliases: ['Yarvis']);
      expect(w.take('pon música', t0.add(const Duration(seconds: 5))), isNull);
      expect(w.take('Yarvis, abre el correo', t0.add(const Duration(seconds: 6))), 'abre el correo');
    });

    test('normalization and parsing helpers handle edge cases', () {
      expect(WakeWord.normalizeName(null), 'Minerva');
      expect(WakeWord.normalizeName('   ...   '), 'Minerva');
      expect(WakeWord.normalizeName('  Atenea   Pro  '), 'Atenea Pro');
      expect(WakeWord.isDefaultName('minerva'), isTrue);
      expect(WakeWord.isDefaultName('Mínerva'), isTrue);
      expect(WakeWord.isDefaultName('Atenea'), isFalse);
      expect(WakeWord.defaultAliasesFor('Minerva'), WakeWord.defaultMinervaAliases);
      expect(WakeWord.defaultAliasesFor('Atenea'), isEmpty);

      expect(
        WakeWord.parseAliases(' Atena, Athena ; Tenea\n  Mi jefa , , ... '),
        ['Atena', 'Athena', 'Tenea', 'Mi jefa'],
      );
      expect(
        WakeWord.normalizeAliases(['Atenea', 'Atena', 'aténa', 'Athena', '  athena  '], excludeName: 'Atenea'),
        ['Atena', 'Athena'],
      );
    });
  });
}
