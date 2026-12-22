import 'dart:ffi';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/audio_file.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/wake_word.dart';

void main() {
  group('encodeHotwords', () {
    test('pre-tokenizes hotwords with minimum token count and BPE merge order tie-break', () {
      const parakeetTokens = [
        '<unk> 0',
        'er 277',
        'va 526',
        '▁min 626',
        '▁mi 683',
        'ner 1742',
        '▁Min 3104',
        '▁Mi 3533',
      ];
      expect(
        Listener.encodeHotwords(parakeetTokens, ['Minerva', 'minerva']),
        ['▁Min er va :2.0', '▁min er va :2.0'],
      );

      const fastConformerTokens = [
        '<unk> 0',
        'r 6',
        'n 10',
        'er 70',
        '▁mi 74',
        'ne 123',
        'va 125',
        '▁Mi 381',
      ];
      expect(
        Listener.encodeHotwords(fastConformerTokens, ['Minerva', 'minerva'], score: 1.5),
        ['▁Mi n er va :1.5', '▁mi n er va :1.5'],
      );
    });

    test('skips words missing from vocab and deduplicates results', () {
      const tokens = ['▁Min 1', 'er 2', 'va 3'];
      expect(
        Listener.encodeHotwords(tokens, ['', 'Minerva', 'Minerva', 'Desconocida']),
        ['▁Min er va :2.0'],
      );
    });

    test('pre-tokenizes multi-word phrases with word-initial SentencePiece markers', () {
      const tokens = [
        '▁Mi 10',
        '▁ner 20',
        'va 30',
        '▁Hey 40',
        '▁No 50',
      ];
      expect(
        Listener.encodeHotwords(tokens, ['Mi nerva', 'Hey Nova']),
        ['▁Mi ▁ner va :2.0', '▁Hey ▁No va :2.0'],
      );
    });

    test('derives primary and alias hotwords and weights primary above aliases', () {
      expect(
        Listener.hotwordsFor('Minerva', WakeWord.defaultMinervaAliases).primary,
        ['Minerva', 'minerva'],
      );
      final custom = Listener.hotwordsFor('Sofía', ['So', 'Sofia', 'Sofía', 'Soffy', 'Mi jefa']);
      expect(custom.primary, ['Sofía', 'sofía', 'sofia', 'Sofia']);
      expect(custom.aliases, ['Soffy', 'soffy', 'Mi jefa', 'mi jefa']);

      const tokens = ['▁A 1', 'te 2', 'nea 3', 'na 4'];
      expect(
        Listener.encodeWeightedHotwords(
          tokens,
          primary: ['Atenea'],
          aliases: ['Atenea', 'Atena'],
        ),
        ['▁A te nea :2.0', '▁A te na :1.0'],
      );
    });
  });

  group('looksNonSpanish', () {
    test('keeps real Spanish and Spanglish utterances', () {
      for (final text in [
        'Es un modelo muy open source, pero mira los logs en GitHub.',
        'Amazon acaba de sacar el modelo Amazon Ergo de 1,1 trillones.',
        'Pon un vídeo de cómo hacer una tortilla de patatas.',
        'El transcriptor y todo debe estar en el idioma configurado en Minerva.',
      ]) {
        expect(Listener.looksNonSpanish(text), isFalse, reason: text);
      }
    });

    test('flags empty, English, and Finnish misdetections', () {
      for (final text in [
        '',
        '   ',
        'Me neither about.',
        "See. That's it all.",
        "It's a",
        'Mine vähän.',
        "But OpenBot, because else an escritous in MacOS and uses a punter virtual, or something, because I don't want to my rating.",
      ]) {
        expect(Listener.looksNonSpanish(text), isTrue, reason: text);
      }
    });
  });

  group('shouldProbeAtFrame', () {
    test('probes at frame 10, 20, 30, and every 20 frames thereafter', () {
      for (final f in [0, 1, 5, 9, 11, 15, 25, 35, 40, 45, 60, 69]) {
        expect(Listener.shouldProbeAtFrame(f), isFalse, reason: 'frame=$f');
      }
      for (final f in [10, 20, 30, 50, 70, 90]) {
        expect(Listener.shouldProbeAtFrame(f), isTrue, reason: 'frame=$f');
      }
    });
  });

  group('language-aware local STT', () {
    final models = Platform.environment['MINERVA_MODELS_DIR'] ??
        '${Platform.environment['HOME']}/Library/Application Support/com.kidandcat.minerva/models';
    final ready = Platform.isMacOS &&
        File('$models/$vadFile').existsSync() &&
        File('$models/$parakeetDir/tokens.txt').existsSync() &&
        File('$models/$fastConformerEsDir/tokens.txt').existsSync();

    Future<Float32List> synth(Directory tmp, String name, String voice, String text) async {
      final aiff = '${tmp.path}/$name.aiff';
      final r = await Process.run('say', ['-v', voice, '-o', aiff, text]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final raw = await AudioFile.decode(aiff);
      // Pad with realistic leading/trailing silence so VAD & encoder see full onsets/offsets.
      return Float32List(4800 + raw.length + 8000)..setAll(4800, raw);
    }

    test('transcribes short Spanish words accurately and switches languages live', () async {
      final lib = [
        for (final mode in ['Debug', 'Release']) 'build/macos/Build/Products/$mode/libsherpa-onnx-c-api.dylib',
      ].where((f) => File(f).existsSync());
      if (lib.isEmpty) {
        markTestSkipped('build the macOS app first (no libsherpa-onnx-c-api.dylib)');
        return;
      }
      DynamicLibrary.open(lib.first);

      final tmp = Directory.systemTemp.createTempSync('minerva-stt-lang-test');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final Listener listener;
      try {
        listener = await Listener.start(
          vadModel: '$models/$vadFile',
          parakeetDir: '$models/$parakeetDir',
          language: 'es',
          languageModelDir: '$models/$fastConformerEsDir',
        );
      } catch (e) {
        markTestSkipped('sherpa-onnx did not load here: $e');
        return;
      }
      addTearDown(listener.dispose);
      expect(listener.language, 'es');

      // Short Spanish utterances that Parakeet v3 alone tends to misdetect as English.
      final si = await synth(tmp, 'si', 'Mónica', 'Sí');
      final minerva = await synth(tmp, 'minerva', 'Mónica', 'Minerva');
      final vale = await synth(tmp, 'vale', 'Mónica', 'Vale');
      final dime = await synth(tmp, 'dime', 'Mónica', 'Dime');

      expect((await listener.transcribe(si)).toLowerCase(), contains('sí'));
      expect(WakeWord.strip(await listener.transcribe(minerva)), '');
      expect((await listener.transcribe(vale)).toLowerCase(), contains('vale'));
      expect((await listener.transcribe(dime)).toLowerCase(), contains('dime'));

      // Silence must stay empty (no hotword hallucination).
      expect(await listener.transcribe(Float32List(16000)), isEmpty);

      // Streaming mic path (add + flush) picks up speech cut off without trailing silence
      // and delivers the Utterance before flush() completes.
      final aiffCut = '${tmp.path}/cut.aiff';
      final cutRes = await Process.run('say', ['-v', 'Mónica', '-o', aiffCut, 'Dime qué hora es']);
      expect(cutRes.exitCode, 0, reason: '${cutRes.stderr}');
      final rawCut = await AudioFile.decode(aiffCut);
      // Trim trailing silence so VAD has NOT seen endSilence (0.4 s) yet when flush() runs.
      var end = rawCut.length;
      while (end > 0 && rawCut[end - 1].abs() < 0.02) {
        end--;
      }
      final noTrail = Float32List(3200 + end)..setAll(3200, Float32List.sublistView(rawCut, 0, end));
      final flushedEvents = <HeardEvent>[];
      final sub = listener.events.listen(flushedEvents.add);
      addTearDown(sub.cancel);
      for (var i = 0; i < noTrail.length; i += 512) {
        final stop = i + 512 < noTrail.length ? i + 512 : noTrail.length;
        listener.add(Float32List.sublistView(noTrail, i, stop));
      }
      await listener.flush().timeout(const Duration(seconds: 10));
      final flushedUtterances = flushedEvents.whereType<Utterance>().toList();
      expect(flushedUtterances, hasLength(1));
      expect(flushedUtterances.single.text.toLowerCase(), contains('hora'));

      // Flushing pure silence emits nothing.
      flushedEvents.clear();
      listener.add(Float32List(8000));
      await listener.flush().timeout(const Duration(seconds: 10));
      expect(flushedEvents.whereType<Utterance>(), isEmpty);

      // Streaming mic path (add + flush) also picks up "Minerva" cleanly in Spanish mode.
      final nextUtterance = listener.events.where((e) => e is Utterance).cast<Utterance>().first;
      listener.add(minerva);
      await listener.flush().timeout(const Duration(seconds: 10));
      final streamed = await nextUtterance.timeout(const Duration(seconds: 10));
      expect(WakeWord.strip(streamed.text), '');

      // VAD-only mode (mic muted) detects speech start and end without running STT or emitting Utterance.
      flushedEvents.clear();
      listener.setVadOnly(true);
      final vadClip = Float32List(noTrail.length + 16000)..setAll(0, noTrail);
      for (var i = 0; i < vadClip.length; i += 512) {
        final stop = i + 512 < vadClip.length ? i + 512 : vadClip.length;
        listener.add(Float32List.sublistView(vadClip, i, stop));
      }
      await listener.events
          .where((e) => e is SpeechDropped)
          .first
          .timeout(const Duration(seconds: 10));
      expect(flushedEvents.whereType<SpeechStarted>(), isNotEmpty);
      expect(flushedEvents.whereType<SpeechDropped>(), isNotEmpty);
      expect(flushedEvents.whereType<Utterance>(), isEmpty, reason: 'VAD-only mode must never emit Utterance');

      // Leaving VAD-only mode drops any mid-sentence muted speech so it is never transcribed on unmute.
      flushedEvents.clear();
      for (var i = 0; i < noTrail.length; i += 512) {
        final stop = i + 512 < noTrail.length ? i + 512 : noTrail.length;
        listener.add(Float32List.sublistView(noTrail, i, stop));
      }
      listener.setVadOnly(false);
      await listener.flush().timeout(const Duration(seconds: 10));
      expect(flushedEvents.whereType<Utterance>(), isEmpty, reason: 'muted speech must not leak after unmute');

      // Adaptive noise floor: calibrates on steady background noise, captures speech on top,
      // and closes the utterance naturally without flush() even while background noise continues.
      flushedEvents.clear();
      final rng = Random(42);
      Float32List steadyNoise(int count, double rms) {
        final buf = Float32List(count);
        for (var i = 0; i < count; i++) {
          buf[i] = (rng.nextDouble() * 2 - 1) * rms * 1.7320508;
        }
        return buf;
      }

      // 2.5 s of steady background noise (0.015 RMS) calibrates the ambient floor without triggering STT.
      final warmupNoise = steadyNoise(40000, 0.015);
      for (var i = 0; i < warmupNoise.length; i += 512) {
        final stop = i + 512 < warmupNoise.length ? i + 512 : warmupNoise.length;
        listener.add(Float32List.sublistView(warmupNoise, i, stop));
      }
      // Speech mixed on top of the same steady background noise, followed by 1.2 s of continuing noise.
      final noisyFuture = listener.events.where((e) => e is Utterance).cast<Utterance>().first;
      final noisySpeech = Float32List(rawCut.length + 19200);
      final bgAfter = steadyNoise(noisySpeech.length, 0.015);
      for (var i = 0; i < noisySpeech.length; i++) {
        noisySpeech[i] = bgAfter[i] + (i < rawCut.length ? rawCut[i] : 0.0);
      }
      for (var i = 0; i < noisySpeech.length; i += 512) {
        final stop = i + 512 < noisySpeech.length ? i + 512 : noisySpeech.length;
        listener.add(Float32List.sublistView(noisySpeech, i, stop));
      }
      final noisyUtterance = await noisyFuture.timeout(const Duration(seconds: 10));
      expect(noisyUtterance.text.toLowerCase(), contains('hora'));
      listener.reset();

      // Live switch to English (unloads Spanish specialist, keeps Parakeet v3 + Minerva hotword).
      await listener.setLanguage('en');
      expect(listener.language, 'en');
      final yesEn = await synth(tmp, 'yes_en', 'Daniel', 'Yes');
      final breadEn = await synth(tmp, 'bread_en', 'Daniel', 'Remind me to buy bread tomorrow morning.');
      expect((await listener.transcribe(yesEn)).toLowerCase(), contains('yes'));
      final breadText = (await listener.transcribe(breadEn)).toLowerCase();
      expect(breadText, contains('bread'));
      expect(breadText, contains('tomorrow'));

      // Live switch back to Spanish restores short-utterance Spanish recognition immediately.
      await listener.setLanguage('es', modelDir: '$models/$fastConformerEsDir');
      expect(listener.language, 'es');
      expect((await listener.transcribe(si)).toLowerCase(), contains('sí'));

      // Live hotword switch boosts a custom wake word without hallucinating on silence.
      final atenea = await synth(tmp, 'atenea', 'Mónica', 'Atenea');
      await listener.setHotwords(['Atenea', 'atenea'], aliasHotwords: ['Atena', 'Athena']);
      expect(listener.hotwords, ['Atenea', 'atenea']);
      expect(listener.aliasHotwords, ['Atena', 'Athena']);
      expect(
        WakeWord.strip(await listener.transcribe(atenea), name: 'Atenea', aliases: ['Atena', 'Athena']),
        '',
      );
      expect(await listener.transcribe(Float32List(16000)), isEmpty);
      await listener.setHotwords(Listener.defaultHotwords);
    }, skip: ready ? false : 'speech models not installed', timeout: const Timeout(Duration(minutes: 2)));
  });
}
