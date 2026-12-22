import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/speaker_id.dart';
import 'package:minerva/voice/voice_profile.dart';
import 'package:minerva/voice/voice_speakers.dart';

import '../support/file_mode.dart';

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

  VoiceIdentity? id(
    Float32List voice, {
    double seconds = 2,
    List<Float32List> windows = const [],
    int t = 0,
    VoiceChannel channel = VoiceChannel.mac,
    bool learn = true,
  }) =>
      SpeakerId.identify(
        owner: owner,
        others: others,
        voice: voice,
        windows: windows,
        seconds: seconds,
        now: at(t),
        channel: channel,
        learn: learn,
      );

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

    test('short utterances (< 1.5s) only become unknown below shortForeignScore', () {
      enroll();
      final borderline = id(near(0, 0.34, 5), seconds: 1.2)!;
      expect(borderline.kind, SpeakerKind.unsure);
      expect(borderline.isOther, isFalse);
      expect(borderline.level, 0);

      final foreign = id(near(0, 0.20, 5), seconds: 1.2)!;
      expect(foreign.kind, SpeakerKind.unknown);
      expect(foreign.isOther, isTrue);
      expect(foreign.level, 0);
      expect(others.all, isEmpty);

      final guest = others.learn(vec({1: 1}), at(0))!;
      others.setLevel(guest, 2);
      final knownShort = id(near(1, 0.9, 6), seconds: 1.2)!;
      expect(knownShort.kind, SpeakerKind.known);
      expect(knownShort.level, 2);
    });

    test('phone channel learns independently without drifting the Mac profile', () {
      enroll();
      final macBefore = owner.samples;
      final phoneBridge = near(0, 0.65, 2);
      for (var i = 0; i < VoiceProfile.channelReadySamples; i++) {
        final res = id(phoneBridge, seconds: 2.0, t: i, channel: VoiceChannel.phone)!;
        expect(res.kind, SpeakerKind.owner);
      }
      expect(owner.samples, macBefore, reason: 'Mac profile stays untouched');
      expect(owner.phoneSamples, VoiceProfile.channelReadySamples);
      expect(owner.phoneReady, isTrue);

      // A further phone-shifted utterance (0.50 against Mac, >= 0.70 against phone mean) passes on phone.
      final phoneShifted = near(0, 0.50, 2);
      final phoneResult = id(phoneShifted, seconds: 2.0, t: 10, channel: VoiceChannel.phone)!;
      expect(phoneResult.kind, SpeakerKind.owner);
      expect(phoneResult.level, 3);
      expect(owner.scoreOf(phoneShifted, channel: VoiceChannel.mac), lessThan(VoiceProfile.learnScore));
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
      final ana = others.learn(near(0, 0.5, 1), at(0))!;
      others.rename(ana, 'Ana');
      others.setLevel(ana, 2);
      final o = id(near(0, 0.5, 1))!;
      expect(o.kind, SpeakerKind.known);
      expect(o.label, 'Ana');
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

      test('one isolated unknown stretch in >= 3 stretches becomes unsure instead of foreign', () {
        enroll();
        final beforeOwner = owner.samples;
        final res = id(
          near(0, 0.8, 1),
          windows: [vec({0: 1}), near(0, 0.7, 2), near(0, 0.2, 3), vec({0: 1})],
        )!;
        expect(res.kind, SpeakerKind.unsure);
        expect(res.isOther, isFalse);
        expect(res.level, 0);
        expect(res.mixedWith, 'unclear stretch');
        expect(owner.samples, beforeOwner, reason: 'no learning from unclear stretch');
        expect(others.all, isEmpty);
      });

      test('two unknown stretches out of 4 remain unknown mixed with owner', () {
        enroll();
        final res = id(
          near(0, 0.8, 1),
          windows: [vec({0: 1}), near(0, 0.15, 3), near(0, 0.10, 4), vec({0: 1})],
        )!;
        expect(res.kind, SpeakerKind.unknown);
        expect(res.isOther, isTrue);
        expect(res.level, 0);
        expect(res.mixedWith, 'owner');
      });

      test('one known-profile stretch out of 4 still returns that known speaker', () {
        enroll();
        final guest = others.learn(vec({1: 1}), at(0))!;
        others.setLevel(guest, 1);
        final res = id(
          near(0, 0.8, 1),
          windows: [vec({0: 1}), near(0, 0.7, 2), vec({1: 1}), vec({0: 1})],
          t: 5,
        )!;
        expect(res.kind, SpeakerKind.known);
        expect(res.isOther, isTrue);
        expect(res.level, 1);
        expect(res.mixedWith, 'owner');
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

      test('calibrated windowForeignScore (0.28) catches 0.27 stretch while keeping 0.35 stretch as owner', () {
        enroll();
        final mixed = id(near(0, 0.8, 1), windows: [vec({0: 1}), near(0, 0.27, 4)])!;
        expect(mixed.kind, SpeakerKind.unknown);
        expect(mixed.level, 0);
        expect(mixed.mixedWith, 'owner');

        final me = id(near(0, 0.8, 1), windows: [vec({0: 1}), near(0, 0.35, 4)])!;
        expect(me.kind, SpeakerKind.owner);
        expect(me.mixedWith, isNull);
      });
    });

    test('calibrated shortForeignScore (0.30) classifies 0.27 short clip as unknown', () {
      enroll();
      final foreign = id(near(0, 0.27, 5), seconds: 1.2)!;
      expect(foreign.kind, SpeakerKind.unknown);
      expect(foreign.level, 0);
      final borderline = id(near(0, 0.34, 5), seconds: 1.2)!;
      expect(borderline.kind, SpeakerKind.unsure);
    });

    test('ambiguousMargin (0.06) turns near-tie with a competing profile into unsure', () {
      enroll();
      final rival = others.learn(vec({1: 1}), at(0))!;
      others.setLevel(rival, 0);
      // Mix axes 0 and 1 so ownerScore (~0.62) beats rival (~0.59) by < 0.06.
      final ambiguous = vec({0: 0.62, 1: 0.59, 2: sqrt(1 - 0.62 * 0.62 - 0.59 * 0.59)});
      final res = id(ambiguous)!;
      expect(res.kind, SpeakerKind.unsure);
      expect(res.level, 0);
    });

    test('identify(learn: false) classifies without mutating owner or others and returns null while enrolling', () {
      expect(id(vec({0: 1}), learn: false), isNull);
      expect(owner.samples, 0);
      expect(others.all, isEmpty);

      enroll();
      final beforeOwner = owner.samples;
      final known = others.learn(vec({1: 1}), at(0))!;
      final beforeKnownCount = known.count;
      final beforeKnownHeard = known.lastHeard;

      expect(id(near(0, 0.9, 5), t: 10, learn: false)!.kind, SpeakerKind.owner);
      expect(owner.samples, beforeOwner);

      expect(id(near(1, 0.9, 6), t: 11, learn: false)!.kind, SpeakerKind.known);
      expect(known.count, beforeKnownCount);
      expect(known.lastHeard, beforeKnownHeard);

      expect(id(vec({2: 1}), t: 12, learn: false)!.kind, SpeakerKind.unknown);
      expect(others.all, hasLength(1), reason: 'must not create a new anonymous profile');

      final mixed = id(near(0, 0.8, 1), windows: [vec({0: 1}), vec({1: 1})], t: 13, learn: false)!;
      expect(mixed.kind, SpeakerKind.known);
      expect(known.lastHeard, beforeKnownHeard);
    });

    group('identifyBargeIn', () {
      test('returns null when owner is not enrolled or probe is shorter than bargeInMinSeconds', () {
        expect(
          SpeakerId.identifyBargeIn(owner: owner, others: others, voice: vec({0: 1}), seconds: 0.8),
          isNull,
        );
        enroll();
        expect(
          SpeakerId.identifyBargeIn(
            owner: owner,
            others: others,
            voice: vec({0: 1}),
            seconds: SpeakerId.bargeInMinSeconds - 0.05,
          ),
          isNull,
        );
      });

      test('matches owner and authorized/level-0 known speakers at bargeInMatchScore (0.52) with no mutation', () {
        enroll();
        final beforeOwner = owner.samples;
        final me = SpeakerId.identifyBargeIn(
          owner: owner,
          others: others,
          voice: near(0, 0.53, 5),
          seconds: 0.75,
        )!;
        expect(me.kind, SpeakerKind.owner);
        expect(me.level, 3);
        expect(owner.samples, beforeOwner);

        final guest = others.learn(vec({1: 1}), at(0))!;
        others.setLevel(guest, 2);
        final knownCount = guest.count;
        final knownAuth = SpeakerId.identifyBargeIn(
          owner: owner,
          others: others,
          voice: near(1, 0.53, 6),
          seconds: 0.75,
        )!;
        expect(knownAuth.kind, SpeakerKind.known);
        expect(knownAuth.level, 2);
        expect(guest.count, knownCount);

        final blocked = others.learn(vec({2: 1}), at(0))!;
        others.setLevel(blocked, 0);
        final knownZero = SpeakerId.identifyBargeIn(
          owner: owner,
          others: others,
          voice: near(2, 0.53, 7),
          seconds: 0.75,
        )!;
        expect(knownZero.kind, SpeakerKind.known);
        expect(knownZero.level, 0);
      });

      test('classifies unknown, borderline unsure, ambiguous near-tie, and phone channel accurately', () {
        enroll();
        final shortUnknown = SpeakerId.identifyBargeIn(
          owner: owner,
          others: others,
          voice: near(0, 0.25, 5),
          seconds: 0.8,
        )!;
        expect(shortUnknown.kind, SpeakerKind.unknown);
        expect(shortUnknown.level, 0);

        final longUnknown = SpeakerId.identifyBargeIn(
          owner: owner,
          others: others,
          voice: near(0, 0.35, 5),
          seconds: 1.5,
        )!;
        expect(longUnknown.kind, SpeakerKind.unknown);
        expect(longUnknown.level, 0);

        final unsure = SpeakerId.identifyBargeIn(
          owner: owner,
          others: others,
          voice: near(0, 0.45, 5),
          seconds: 0.8,
        )!;
        expect(unsure.kind, SpeakerKind.unsure);
        expect(unsure.level, 0);

        final rival = others.learn(vec({1: 1}), at(0))!;
        others.setLevel(rival, 0);
        final nearTie = vec({0: 0.55, 1: 0.52, 2: sqrt(1 - 0.55 * 0.55 - 0.52 * 0.52)});
        expect(
          SpeakerId.identifyBargeIn(owner: owner, others: others, voice: nearTie, seconds: 0.8)!.kind,
          SpeakerKind.unsure,
        );

        // Phone channel mean assists phone barge-in probes once phoneReady.
        final phoneVoice = near(0, 0.45, 3);
        for (var i = 0; i < VoiceProfile.channelReadySamples; i++) {
          owner.confirmed(phoneVoice, 2.0, channel: VoiceChannel.phone);
        }
        expect(owner.phoneReady, isTrue);
        expect(
          SpeakerId.identifyBargeIn(
            owner: owner,
            others: others,
            voice: phoneVoice,
            seconds: 0.75,
            channel: VoiceChannel.phone,
          )!
              .kind,
          SpeakerKind.owner,
        );
        expect(
          SpeakerId.identifyBargeIn(
            owner: owner,
            others: others,
            voice: phoneVoice,
            seconds: 0.75,
            channel: VoiceChannel.mac,
          )!
              .kind,
          SpeakerKind.unsure,
        );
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
      expect(others.rename(a, 'Ana'), isNull);
      expect(others.rename(b, 'ana'), contains('already called'));
      expect(b.name, isNull);
      expect(others.rename(a, ''), isNull);
      expect(a.label, 'voice 1');
    });

    test('merge keeps the target\'s level and name, adds the samples; delete forgets', () {
      final a = others.learn(vec({1: 1}), at(0))!;
      others.learn(vec({1: 1}), at(1), into: a);
      final b = others.learn(vec({2: 1}), at(5))!;
      others.rename(a, 'Ana');
      others.setLevel(b, 2);
      others.merge(a, b);
      expect(others.all, [b]);
      expect(b.count, 3);
      expect(b.level, 2);
      expect(b.name, 'Ana');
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
      others.rename(a, 'Ana');
      others.setLevel(a, 1);
      await others.saved;
      final f = File('${tmp.path}/voice_speakers.json');
      expectPosixMode(f.path, '600');
      final again = VoiceSpeakers(f.path, model: 'm');
      await again.load();
      expect(again.all.single.name, 'Ana');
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
      others.rename(others.find('1')!, 'Ana');
      final added = others.learn(vec({100: 1}), at(1000))!;
      expect(others.all, hasLength(VoiceSpeakers.maxProfiles));
      expect(others.find('1'), isNotNull);
      expect(others.find('2'), isNull);
      expect(added.id, VoiceSpeakers.maxProfiles + 1);
    });
  });
}
