import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/speaker_id.dart';
import 'package:minerva/voice/voice_profile.dart';
import 'package:minerva/voice/voice_speakers.dart';

/// An embedding: [parts] (axis → weight) of a 192-dimension space, so scores are exact
/// (a voice per axis; cos θ·axis a + sin θ·axis b scores cos θ against a).
Float32List vec(Map<int, double> parts) {
  final v = Float32List(192);
  parts.forEach((i, w) => v[i] = w);
  return v;
}

/// A voice that scores [score] against axis [a], the rest on axis [b].
Float32List near(int a, double score, int b) => vec({a: score, b: sqrt(1 - score * score)});

void main() {
  late Directory tmp;
  late VoiceProfile owner;
  late VoiceSpeakers others;
  final t0 = DateTime(2026, 11, 29, 12);
  DateTime at(int seconds) => t0.add(Duration(seconds: seconds));

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-speakers-test');
    owner = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
    others = VoiceSpeakers('${tmp.path}/voice_speakers.json', model: 'm');
  });
  tearDown(() async {
    await others.saved;
    await owner.saved;
    tmp.deleteSync(recursive: true);
  });

  void enroll() {
    for (var i = 0; i < VoiceProfile.enrollSamples; i++) {
      owner.hear(vec({0: 1}), 2);
    }
    expect(owner.ready, isTrue);
  }

  VoiceIdentity? id(Float32List voice, {double seconds = 2, List<Float32List> windows = const [], int t = 0}) =>
      SpeakerId.identify(owner: owner, others: others, voice: voice, windows: windows, seconds: seconds, now: at(t));

  group('SpeakerId', () {
    test('nothing is judged while the owner\'s profile enrolls (it still learns)', () {
      expect(id(vec({0: 1})), isNull);
      expect(owner.samples, 1);
      expect(others.all, isEmpty);
    });

    test('the owner: level 3, and the profile learns from a long clear utterance', () {
      enroll();
      final before = owner.samples;
      final me = id(near(0, 0.9, 5))!;
      expect(me.kind, SpeakerKind.owner);
      expect(me.level, 3);
      expect(me.label, 'owner');
      expect(owner.samples, before + 1);
      id(near(0, 0.9, 5), seconds: 1.2);
      expect(owner.samples, before + 1, reason: 'too short to learn from');
    });

    test('an unknown voice: level 0, and a long one starts an anonymous profile that it matches next time', () {
      enroll();
      final short = id(vec({1: 1}), seconds: 1.2)!;
      expect(short.kind, SpeakerKind.unknown);
      expect(short.level, 0);
      expect(others.all, isEmpty, reason: 'too short to start a profile');

      final first = id(vec({1: 1}), t: 1)!;
      expect(first.kind, SpeakerKind.unknown);
      expect(first.profile?.label, 'voice 1');
      expect(others.all.single.count, 1);

      final again = id(near(1, 0.95, 6), t: 2)!;
      expect(again.kind, SpeakerKind.known);
      expect(again.level, 0);
      expect(again.label, 'voice 1');
      expect(others.all.single.count, 2);
      expect(others.all.single.lastHeard, at(2));

      // The owner gives it a level: it is taken at that level from then on.
      others.setLevel(others.all.single, 1);
      expect(id(vec({1: 1}), t: 3)!.level, 1);
    });

    test('unsure (maybe the owner): level 0 until confirmed, no profile learns from it', () {
      enroll();
      final before = owner.samples;
      final u = id(near(0, 0.47, 2))!;
      expect(u.kind, SpeakerKind.unsure);
      expect(u.level, 0);
      expect(u.label, 'owner');
      expect(owner.samples, before);
      expect(others.all, isEmpty);
    });

    test('a voice closer to another profile than to the owner is that profile, even if near the owner', () {
      enroll();
      final olga = others.learn(near(0, 0.5, 1), at(0))!;
      others.rename(olga, 'Olga');
      others.setLevel(olga, 2);
      final o = id(near(0, 0.5, 1))!;
      expect(o.kind, SpeakerKind.known);
      expect(o.label, 'Olga');
      expect(o.level, 2);
    });

    group('over the whole utterance, stretch by stretch', () {
      test('"Minerva" by the owner and the request by a level 1 voice: level 1, mixed', () {
        enroll();
        final guest = others.learn(vec({1: 1}), at(0))!;
        others.setLevel(guest, 1);
        final ownerSamples = owner.samples;
        final guestSamples = guest.count;
        // The whole leans to the owner, but its last stretches are the guest's.
        final mixed = id(near(0, 0.8, 1), windows: [vec({0: 1}), near(0, 0.6, 1), vec({1: 1}), vec({1: 1})], t: 5)!;
        expect(mixed.kind, SpeakerKind.known);
        expect(mixed.level, 1);
        expect(mixed.label, 'voice 1');
        expect(mixed.mixedWith, 'owner');
        // Nothing learns from a mixed utterance.
        expect(owner.samples, ownerSamples);
        expect(guest.count, guestSamples);
        expect(guest.lastHeard, at(5));
      });

      test('a stretch clearly far from the owner\'s voice makes it an unknown voice\'s: level 0', () {
        enroll();
        final mixed = id(near(0, 0.8, 1), windows: [vec({0: 1}), vec({3: 1})])!;
        expect(mixed.kind, SpeakerKind.unknown);
        expect(mixed.level, 0);
        expect(mixed.mixedWith, 'owner');
        expect(others.all, isEmpty, reason: 'no profile starts from a mixed utterance');
      });

      test('the owner alone, with a weaker stretch (a breath, a pause): still the owner', () {
        enroll();
        final me = id(near(0, 0.8, 1), windows: [vec({0: 1}), near(0, 0.35, 4), near(0, 0.9, 4)])!;
        expect(me.kind, SpeakerKind.owner);
        expect(me.mixedWith, isNull);
        expect(me.level, 3);
      });

      test('an unsure whole with a stretch of the owner\'s is still unsure (not mixed)', () {
        enroll();
        final u = id(near(0, 0.47, 2), windows: [vec({0: 1}), near(0, 0.4, 2)])!;
        expect(u.kind, SpeakerKind.unsure);
        expect(u.mixedWith, isNull);
      });

      test('the least-trusted voice decides: unsure (2.9) over the owner, a level 2 guest over unsure', () {
        enroll();
        final guest = others.learn(vec({1: 1}), at(0))!;
        others.setLevel(guest, 2);
        final g = id(near(0, 0.47, 2), windows: [vec({1: 1})])!;
        expect(g.kind, SpeakerKind.known);
        expect(g.level, 2);
        expect(g.mixedWith, 'owner');
      });
    });
  });

  group('VoiceSpeakers', () {
    test('finds a profile by "last", its number or its name, accents and case aside', () {
      final a = others.learn(vec({1: 1}), at(0))!;
      final b = others.learn(vec({2: 1}), at(10))!;
      expect(others.find('last'), b);
      expect(others.find('última'), b);
      expect(others.find('1'), a);
      expect(others.find('voice 2'), b);
      expect(others.find('voz 1'), a);
      expect(others.find('#2'), b);
      expect(others.rename(a, 'Óscar'), isNull);
      expect(others.find('oscar'), a);
      expect(others.find('nadie'), isNull);
      expect(others.find('9'), isNull);
      others.heard(a, at(20));
      expect(others.find('last'), a);
    });

    test('names are unique; an empty name makes it anonymous again', () {
      final a = others.learn(vec({1: 1}), at(0))!;
      final b = others.learn(vec({2: 1}), at(0))!;
      expect(others.rename(a, 'Olga'), isNull);
      expect(others.rename(b, 'olga'), contains('already called'));
      expect(b.name, isNull);
      expect(others.rename(a, ''), isNull);
      expect(a.label, 'voice 1');
    });

    test('merge keeps the target\'s level and name, adds the samples; delete forgets', () {
      final a = others.learn(vec({1: 1}), at(0))!;
      others.learn(vec({1: 1}), at(1), into: a);
      final b = others.learn(vec({2: 1}), at(5))!;
      others.rename(a, 'Olga');
      others.setLevel(b, 2);
      others.merge(a, b);
      expect(others.all, [b]);
      expect(b.count, 3);
      expect(b.level, 2);
      expect(b.name, 'Olga');
      // The merged mean is between both voices, weighted by samples.
      expect(others.best(vec({1: 1}))!.$2, greaterThan(others.best(vec({2: 1}))!.$2));
      others.delete(b);
      expect(others.all, isEmpty);
    });

    test('levels stay within 0..3', () {
      final a = others.learn(vec({1: 1}), at(0))!;
      others.setLevel(a, 7);
      expect(a.level, 3);
      others.setLevel(a, -1);
      expect(a.level, 0);
    });

    test('saved privately and read back, only for the same model', () async {
      final a = others.learn(vec({1: 1}), at(0))!;
      others.rename(a, 'Olga');
      others.setLevel(a, 1);
      await others.saved;
      final f = File('${tmp.path}/voice_speakers.json');
      expect(f.statSync().modeString(), 'rw-------');
      final again = VoiceSpeakers(f.path, model: 'm');
      await again.load();
      expect(again.all.single.name, 'Olga');
      expect(again.all.single.level, 1);
      expect(again.best(vec({1: 1}))!.$2, closeTo(1, 1e-6));
      expect(again.learn(vec({2: 1}), at(1))!.id, 2, reason: 'numbers are not reused');
      final otherModel = VoiceSpeakers(f.path, model: 'other');
      await otherModel.load();
      expect(otherModel.all, isEmpty);
      await again.saved;
    });

    test('full: the anonymous level 0 voice heard longest ago makes room; named ones stay', () async {
      for (var i = 0; i < VoiceSpeakers.maxProfiles; i++) {
        others.learn(vec({i % 192: 1, (i + 1) % 192: 0.5}), at(i));
      }
      others.rename(others.find('1')!, 'Olga');
      final added = others.learn(vec({100: 1}), at(1000))!;
      expect(others.all, hasLength(VoiceSpeakers.maxProfiles));
      expect(others.find('1'), isNotNull);
      expect(others.find('2'), isNull);
      expect(added.id, VoiceSpeakers.maxProfiles + 1);
    });
  });
}
