import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/audio_file.dart';
import 'package:minerva/voice/listener.dart';
import 'package:minerva/voice/model_store.dart';
import 'package:minerva/voice/speaker_id.dart';
import 'package:minerva/voice/voice_profile.dart';

import '../support/file_mode.dart';
import 'package:minerva/voice/voice_speakers.dart';

/// A voice: [base] plus a little noise, as embeddings of one speaker vary.
Float32List voiceLike(List<double> base, Random r, {double noise = 0.3}) =>
    Float32List.fromList([for (final v in base) v + noise * (r.nextDouble() - 0.5)]);

Float32List unitAxisMix(int a, double score, int b) {
  final v = Float32List(192);
  v[a] = score;
  v[b] = sqrt(1 - score * score);
  return v;
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('minerva-voice-test'));
  tearDown(() => tmp.deleteSync(recursive: true));

  final r = Random(7);
  final owner = [for (var i = 0; i < 192; i++) r.nextDouble() - 0.5];
  final other = [for (var i = 0; i < 192; i++) r.nextDouble() - 0.5];

  test('enrolls the first long utterances, then tells the owner from other voices', () async {
    final p = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
    // Nothing is judged while enrolling, and short utterances teach nothing.
    expect(p.hear(voiceLike(owner, r), 1.2), VoiceMatch.unsure);
    expect(p.samples, 0);
    for (var i = 0; i < VoiceProfile.enrollSamples; i++) {
      expect(p.ready, isFalse);
      expect(p.hear(voiceLike(other, r), 0.5), VoiceMatch.unsure);
      expect(p.hear(voiceLike(owner, r), 2), VoiceMatch.unsure);
    }
    expect(p.ready, isTrue);
    expect(p.samples, VoiceProfile.enrollSamples);

    expect(p.hear(voiceLike(owner, r), 2), VoiceMatch.owner);
    expect(p.samples, VoiceProfile.enrollSamples + 1);
    // Another voice is not learned from.
    expect(p.hear(voiceLike(other, r), 2), VoiceMatch.foreign);
    expect(p.samples, VoiceProfile.enrollSamples + 1);
    // Too short to tell.
    expect(p.hear(voiceLike(other, r), 0.8), VoiceMatch.unsure);
    await p.saved;
  });

  test('keeps the last score, and learns from an utterance the owner confirmed', () async {
    final p = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
    // Not judged while enrolling.
    p.hear(voiceLike(owner, r), 2);
    expect(p.lastScore, isNull);
    for (var i = 1; i < VoiceProfile.enrollSamples; i++) {
      p.hear(voiceLike(owner, r), 2);
    }
    expect(p.ready, isTrue);
    p.hear(voiceLike(owner, r), 2);
    expect(p.lastScore, greaterThanOrEqualTo(VoiceProfile.learnScore));
    p.hear(voiceLike(other, r), 2);
    expect(p.lastScore, lessThan(VoiceProfile.foreignScore));
    // Too short to judge.
    p.hear(voiceLike(owner, r), 0.5);
    expect(p.lastScore, isNull);

    final learned = p.samples;
    // Confirmed but too short, or already learned by hear: nothing more.
    p.confirmed(voiceLike(other, r), 1.2);
    p.confirmed(voiceLike(owner, r), 2);
    expect(p.samples, learned);
    // The owner confirmed a voice the profile did not take as theirs: it learns it.
    p.confirmed(voiceLike(other, r), 2);
    expect(p.samples, learned + 1);
    // Wrong size (another model's embedding): ignored.
    p.confirmed(Float32List(10), 2);
    expect(p.samples, learned + 1);
    await p.saved;
  });

  test('phone channel profile warms up safely, scores max(mac, phone), persists, and resets', () async {
    final path = '${tmp.path}/voice_profile.json';
    final p = VoiceProfile(path, model: 'm');
    for (var i = 0; i < VoiceProfile.enrollSamples; i++) {
      p.hear(unitAxisMix(0, 1.0, 1), 2);
    }
    expect(p.ready, isTrue);
    expect(p.phoneReady, isFalse);

    // Before phoneReady, foreign voices on phone are still rejected and do not teach phone mean.
    expect(p.hear(unitAxisMix(2, 1.0, 3), 2, channel: VoiceChannel.phone), VoiceMatch.foreign);
    expect(p.phoneSamples, 0);

    // Confirming or clear-matching phone-shifted samples builds the phone channel mean independently.
    final phoneShifted = unitAxisMix(0, 0.50, 1);
    expect(p.hear(phoneShifted, 2, channel: VoiceChannel.phone), VoiceMatch.unsure);
    for (var i = 0; i < VoiceProfile.channelReadySamples; i++) {
      p.confirmed(phoneShifted, 2, channel: VoiceChannel.phone);
    }
    expect(p.phoneSamples, VoiceProfile.channelReadySamples);
    expect(p.phoneReady, isTrue);
    expect(p.samples, VoiceProfile.enrollSamples, reason: 'Mac profile count stays separate');

    // Phone channel now recognizes the phone-shifted voice as owner (score ~ 1.0), Mac still sees 0.50 (unsure).
    expect(p.hear(phoneShifted, 2, channel: VoiceChannel.phone), VoiceMatch.owner);
    expect(p.lastScore, closeTo(1.0, 1e-6));
    expect(p.hear(phoneShifted, 2, channel: VoiceChannel.mac), VoiceMatch.unsure);
    expect(p.lastScore, closeTo(0.50, 1e-6));

    // A voice matching the Mac profile (0.95 on Mac) also passes on phone via max(mac, phone).
    expect(p.hear(unitAxisMix(0, 0.95, 3), 2, learn: false, channel: VoiceChannel.phone), VoiceMatch.owner);
    expect(p.lastScore, closeTo(0.95, 1e-6));

    await p.saved;
    final reloaded = VoiceProfile(path, model: 'm');
    await reloaded.load();
    expect(reloaded.ready, isTrue);
    expect(reloaded.phoneReady, isTrue);
    expect(reloaded.phoneSamples, p.phoneSamples);
    expect(reloaded.hear(phoneShifted, 2, learn: false, channel: VoiceChannel.phone), VoiceMatch.owner);

    // Legacy JSON without 'phone' or corrupt 'phone' keeps Mac profile intact.
    final legacyMap = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    legacyMap['phone'] = {'count': 'bad', 'mean': [1, 2]};
    await File(path).writeAsString(jsonEncode(legacyMap));
    final corruptPhone = VoiceProfile(path, model: 'm');
    await corruptPhone.load();
    expect(corruptPhone.ready, isTrue);
    expect(corruptPhone.phoneReady, isFalse);
    expect(corruptPhone.phoneSamples, 0);

    await reloaded.reset();
    expect(reloaded.ready, isFalse);
    expect(reloaded.phoneReady, isFalse);
    expect(reloaded.phoneSamples, 0);
  });

  test('confirmed does nothing while enrolling', () {
    final p = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
    p.confirmed(voiceLike(owner, r), 2);
    expect(p.samples, 0);
  });

  test('confidence: a third per verdict, for the orb gauge', () {
    expect(VoiceProfile.confidence(-0.2), 0);
    expect(VoiceProfile.confidence(VoiceProfile.hopelessScore), 0);
    expect(VoiceProfile.confidence(VoiceProfile.foreignScore), closeTo(1 / 3, 1e-9));
    expect(VoiceProfile.confidence(VoiceProfile.learnScore), closeTo(2 / 3, 1e-9));
    expect(VoiceProfile.confidence(VoiceProfile.confidentScore), closeTo(1, 1e-9));
    expect(VoiceProfile.confidence(1), 1);
    // Monotonic.
    var last = -1.0;
    for (var s = -1.0; s <= 1.0; s += 0.01) {
      final c = VoiceProfile.confidence(s);
      expect(c, greaterThanOrEqualTo(last));
      last = c;
    }
  });

  test('a voice unlike the first ones does not enroll', () async {
    final p = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
    p.hear(voiceLike(owner, r), 2);
    p.hear(voiceLike(other, r), 2);
    expect(p.samples, 1);
    await p.saved;
  });

  test('is saved on disk only for its model, and forgotten on reset', () async {
    final path = '${tmp.path}/voice_profile.json';
    final p = VoiceProfile(path, model: 'm');
    for (var i = 0; i < VoiceProfile.enrollSamples; i++) {
      p.hear(voiceLike(owner, r), 2);
    }
    await p.saved;
    expectPosixMode(path, '600');

    final again = VoiceProfile(path, model: 'm');
    await again.load();
    expect(again.ready, isTrue);
    expect(again.hear(voiceLike(other, r), 2), VoiceMatch.foreign);

    final otherModel = VoiceProfile(path, model: 'n');
    await otherModel.load();
    expect(otherModel.samples, 0);

    await again.reset();
    expect(again.ready, isFalse);
    expect(File(path).existsSync(), isFalse);
  });

  // The real speaker-embedding model, on voices spoken by macOS `say`. Runs only where the model is
  // installed (automatic wake word mode downloads it) and the app was built once.
  group('with the speaker model', () {
    final models = Platform.environment['MINERVA_MODELS_DIR'] ??
        '${Platform.environment['HOME']}/Library/Application Support/com.kidandcat.minerva/models';
    final ready = Platform.isMacOS &&
        File('$models/silero_vad_v5.onnx').existsSync() &&
        File('$models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/tokens.txt').existsSync() &&
        File('$models/$speakerFile').existsSync();

    test('another voice is told apart from the enrolled one', () async {
      final lib = [
        for (final mode in ['Debug', 'Release']) 'build/macos/Build/Products/$mode/libsherpa-onnx-c-api.dylib',
      ].where((f) => File(f).existsSync());
      if (lib.isEmpty) {
        markTestSkipped('build the macOS app first (no libsherpa-onnx-c-api.dylib)');
        return;
      }
      DynamicLibrary.open(lib.first);
      final listener = await Listener.start(
        vadModel: '$models/silero_vad_v5.onnx',
        parakeetDir: '$models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8',
      );
      addTearDown(listener.dispose);
      await listener.identifySpeakers('$models/$speakerFile');
      final utterances = StreamIterator(listener.events.where((e) => e is Utterance).cast<Utterance>());

      Future<Utterance> say(String voice, String text) async {
        final aiff = '${tmp.path}/say.aiff';
        final res = await Process.run('say', ['-v', voice, '-o', aiff, text]);
        expect(res.exitCode, 0, reason: '${res.stderr}');
        final samples = await AudioFile.decode(aiff);
        for (var i = 0; i < samples.length; i += 1600) {
          listener.add(Float32List.sublistView(samples, i, min(i + 1600, samples.length)));
        }
        listener.add(Float32List(16000));
        expect(await utterances.moveNext(), isTrue);
        return utterances.current;
      }

      final p = VoiceProfile('${tmp.path}/voice_profile.json', model: speakerFile);
      for (final text in [
        'Ponme la lista de la compra en la pantalla, por favor.',
        'Ayer estuve hablando con mi hermano sobre las vacaciones.',
        'Recuérdame mañana a las nueve que tengo que llamar al médico.',
        '¿Qué tiempo va a hacer este fin de semana en Madrid?',
        'Busca un restaurante italiano cerca de casa para esta noche.',
      ]) {
        final u = await say('Mónica', text);
        expect(u.voice, isNotNull);
        p.hear(u.voice!, u.seconds);
      }
      expect(p.ready, isTrue);
      final me = await say('Mónica', 'Apunta que el viernes tengo cena con mis amigos.');
      expect(p.hear(me.voice!, me.seconds), isNot(VoiceMatch.foreign));
      final other = await say('Grandpa (Spanish (Spain))', 'Apunta que el viernes tengo cena con mis amigos.');
      expect(p.hear(other.voice!, other.seconds), VoiceMatch.foreign);

      // The owner says "Minerva" and someone else the request, in one breath: not the owner's.
      Future<(Utterance, Duration)> sayMixed(List<(String, String, double)> parts) async {
        final all = <double>[];
        for (final (voice, text, gain) in parts) {
          if (voice.isEmpty) {
            // Short pause inside one utterance (< VAD endSilence so it stays one segment).
            all.addAll(List<double>.filled((gain * 16000).round(), 0));
            continue;
          }
          final aiff = '${tmp.path}/part.aiff';
          expect((await Process.run('say', ['-v', voice, '-o', aiff, text])).exitCode, 0);
          final decoded = await AudioFile.decode(aiff);
          all.addAll(gain == 1.0 ? decoded : [for (final s in decoded) s * gain]);
        }
        final samples = Float32List.fromList(all);
        for (var i = 0; i < samples.length; i += 1600) {
          listener.add(Float32List.sublistView(samples, i, min(i + 1600, samples.length)));
        }
        listener.add(Float32List(16000));
        expect(await utterances.moveNext(), isTrue);
        final u = utterances.current;
        // From the end of the transcription to the utterance here: the voice and its stretches.
        return (u, DateTime.now().difference(u.sttDone));
      }

      final others = VoiceSpeakers('${tmp.path}/voice_speakers.json', model: speakerFile);
      final (mixed, mixedTook) = await sayMixed([
        ('Mónica', 'Minerva,', 1.0),
        ('Grandpa (Spanish (Spain))', 'lee en voz alta los últimos correos del banco y dime cuánto dinero queda en la cuenta.', 1.0),
      ]);
      expect(mixed.windows, isNotEmpty);
      final who = SpeakerId.identify(
          owner: p, others: others, voice: mixed.voice!, windows: mixed.windows, seconds: mixed.seconds, now: DateTime.now())!;
      expect(who.isOwner, isFalse, reason: '$who');
      expect(who.level, 0);

      // Same mixed speakers, with the second speaker 10 dB quieter (gain 0.316): still caught as non-owner.
      final (quietMixed, _) = await sayMixed([
        ('Mónica', 'Minerva,', 1.0),
        ('Grandpa (Spanish (Spain))', 'lee en voz alta los últimos correos del banco y dime cuánto dinero queda en la cuenta.', 0.316),
      ]);
      expect(quietMixed.windows, isNotEmpty);
      final whoQuiet = SpeakerId.identify(
          owner: p, others: others, voice: quietMixed.voice!, windows: quietMixed.windows, seconds: quietMixed.seconds, now: DateTime.now())!;
      expect(whoQuiet.isOwner, isFalse, reason: '$whoQuiet');
      expect(whoQuiet.level, 0);

      // The owner alone with pauses: stays the owner and is not flagged as mixed.
      final (pausedMine, _) = await sayMixed([
        ('Mónica', 'Minerva, lee en voz alta', 1.0),
        ('', '', 0.32),
        ('Mónica', 'los últimos correos del banco.', 1.0),
      ]);
      final mePaused = SpeakerId.identify(
          owner: p, others: others, voice: pausedMine.voice!, windows: pausedMine.windows, seconds: pausedMine.seconds, now: DateTime.now())!;
      expect(mePaused.isOwner, isTrue, reason: '$mePaused');
      expect(mePaused.mixedWith, isNull, reason: '$mePaused');

      final (mine, mineTook) = await sayMixed([
        ('Mónica', 'Minerva, lee en voz alta los últimos correos del banco y dime cuánto dinero queda en la cuenta.', 1.0),
      ]);
      final me2 = SpeakerId.identify(
          owner: p, others: others, voice: mine.voice!, windows: mine.windows, seconds: mine.seconds, now: DateTime.now())!;
      expect(me2.kind, isNot(anyOf(SpeakerKind.known, SpeakerKind.unknown)), reason: '$me2');
      expect(me2.mixedWith, isNull, reason: '$me2');
      // ignore: avoid_print
      print('voice + ${mine.windows.length} stretches of ${mine.seconds.toStringAsFixed(1)}s: ${mineTook.inMilliseconds} ms; '
          'mixed (${mixed.seconds.toStringAsFixed(1)}s, ${mixed.windows.length} stretches): ${mixedTook.inMilliseconds} ms; '
          'owner alone: $me2; mixed: $who; quietMixed: $whoQuiet; paused: $mePaused');
      // Mid-speech barge-in probes (SpeechVoice) verify the owner and reject non-owner voices
      // before Utterance arrives.
      Future<List<SpeechVoice>> collectProbes(String voice, String text) async {
        final aiff = '${tmp.path}/probe.aiff';
        final res = await Process.run('say', ['-v', voice, '-o', aiff, text]);
        expect(res.exitCode, 0, reason: '${res.stderr}');
        final samples = await AudioFile.decode(aiff);
        final probes = <SpeechVoice>[];
        final sub = listener.events.listen((e) {
          if (e is SpeechVoice) probes.add(e);
        });
        try {
          for (var i = 0; i < samples.length; i += 512) {
            listener.add(Float32List.sublistView(samples, i, min(i + 512, samples.length)));
          }
          listener.add(Float32List(16000));
          expect(await utterances.moveNext().timeout(const Duration(seconds: 20)), isTrue);
          return probes;
        } finally {
          await sub.cancel();
        }
      }

      final ownerProbes = await collectProbes(
        'Mónica',
        'Oye Minerva para un momento que quiero cambiar lo que te pedí antes.',
      );
      expect(ownerProbes, isNotEmpty);
      final ownerProbeIds = [
        for (final pr in ownerProbes)
          SpeakerId.identifyBargeIn(owner: p, others: others, voice: pr.voice, seconds: pr.seconds)!,
      ];
      expect(ownerProbeIds.any((id) => id.isOwner && id.level == 3), isTrue, reason: '$ownerProbeIds');

      for (final (otherVoice, line) in [
        ('Grandpa (Spanish (Spain))', 'Oye Minerva para un momento que quiero cambiar lo que te pedí.'),
        ('Paulina', 'Bueno yo creo que deberíamos salir antes de las ocho hoy.'),
        ('Daniel', 'Hey excuse me could you pass the salt over here please.'),
      ]) {
        final probes = await collectProbes(otherVoice, line);
        expect(probes, isNotEmpty, reason: otherVoice);
        final probeIds = [
          for (final pr in probes)
            SpeakerId.identifyBargeIn(owner: p, others: others, voice: pr.voice, seconds: pr.seconds)!,
        ];
        expect(
          probeIds.every((id) => !id.isOwner && id.level == 0),
          isTrue,
          reason: '$otherVoice: $probeIds',
        );
      }

      await others.saved;
      await p.saved;
      // Off again: no voice.
      await listener.identifySpeakers(null);
      expect((await say('Mónica', 'Ponme la lista de la compra, por favor.')).voice, isNull);
    }, skip: ready ? false : 'speaker model not installed', timeout: const Timeout(Duration(minutes: 3)));
  });
}
