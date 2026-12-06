import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/speaker_id.dart';
import 'package:minerva/voice/voice_gate.dart';

void main() {
  final t0 = DateTime(2026, 11, 28, 20);
  DateTime at(int seconds) => t0.add(Duration(seconds: seconds));

  const owner = VoiceIdentity(SpeakerKind.owner, level: 3, score: 0.7, ownerScore: 0.7);
  const unsure = VoiceIdentity(SpeakerKind.unsure, level: 0, score: 0.47, ownerScore: 0.47);
  const mixedUnsure =
      VoiceIdentity(SpeakerKind.unsure, level: 0, score: 0.20, ownerScore: 0.20, mixedWith: 'unclear stretch');
  const stranger = VoiceIdentity(SpeakerKind.unknown, level: 0, score: 0.1, ownerScore: 0.1);
  VoiceIdentity known(int level) => VoiceIdentity(SpeakerKind.known, level: level, score: 0.7, ownerScore: 0.2);

  const take3 = GateDecision(GateVerdict.take, 3);
  const confirm = GateDecision(GateVerdict.confirm);
  const ignore = GateDecision(GateVerdict.ignore);

  test('the owner is taken at level 3, never confirmed; unsure is confirmed first; level 0 is ignored', () {
    final g = VoiceGate();
    expect(g.check(owner, t0), take3);
    expect(g.check(unsure, t0), confirm);
    expect(g.check(stranger, t0), ignore);
    expect(g.check(known(0), t0), ignore);
    expect(g.check(known(1), t0), const GateDecision(GateVerdict.take, 1));
    expect(g.check(known(2), t0), const GateDecision(GateVerdict.take, 2));
    // Even with other people around, the owner's voice is not asked for a fingerprint.
    g.heard(stranger, t0);
    g.heard(known(1), at(1));
    expect(g.check(owner, at(2)), take3);
  });

  test('another voice is never taken as the owner\'s because the owner spoke just before (audit S9)', () {
    final g = VoiceGate();
    g.heard(owner, at(0));
    g.heard(stranger, at(5));
    expect(g.check(stranger, at(5)), ignore);
    // Unsure voices are confirmed with other people around: no more "several voices, take it".
    expect(g.check(unsure, at(10)), confirm);
  });

  test('a confirmation is trusted for a while, only while nobody else is around', () {
    final g = VoiceGate(trust: const Duration(minutes: 10), conversation: const Duration(minutes: 5));
    final s = g.heard(unsure, at(0));
    expect(g.check(unsure, at(0)), confirm);
    g.confirmed([s], at(5));
    expect(s.isOwner, isTrue);
    expect(g.trusted(at(5)), isTrue);
    expect(g.check(unsure, at(300)), take3);
    expect(g.check(mixedUnsure, at(300)), confirm, reason: 'mixed unsure always asks to confirm');
    expect(g.check(null, at(500)), take3);
    expect(g.check(unsure, at(604)), take3);
    expect(g.check(unsure, at(606)), confirm);
    // The trust is not for another voice, and another voice around ends it for unsure ones.
    final g2 = VoiceGate();
    g2.confirmed([g2.heard(unsure, at(0))], at(1));
    expect(g2.check(stranger, at(2)), ignore);
    g2.heard(known(1), at(3));
    expect(g2.othersAround(at(3)), isTrue);
    expect(g2.check(unsure, at(4)), confirm);
    expect(g2.othersAround(at(304)), isFalse);
    expect(g2.check(unsure, at(304)), take3);
  });

  test('too short to judge, alone: taken when the owner spoke lately or is trusted, else confirmed', () {
    final g = VoiceGate(recentOwner: const Duration(minutes: 2));
    expect(g.check(null, at(0)), confirm);
    g.heard(owner, at(0));
    expect(g.check(null, at(60)), take3);
    expect(g.check(null, at(121)), confirm);
  });

  test('too short to judge, with other voices around: the least-trusted level among them', () {
    final g = VoiceGate(conversation: const Duration(minutes: 5));
    g.heard(owner, at(0));
    g.heard(known(2), at(10));
    expect(g.check(null, at(20)), const GateDecision(GateVerdict.take, 2));
    g.heard(known(1), at(30));
    expect(g.check(null, at(40)), const GateDecision(GateVerdict.take, 1));
    g.heard(stranger, at(50));
    expect(g.check(null, at(60)), ignore);
    // Once they are gone, the owner's own rules again.
    g.heard(owner, at(400));
    expect(g.check(null, at(401)), take3);
  });

  test('the conversation window follows the wake word timeout', () {
    final g = VoiceGate(conversation: const Duration(minutes: 5));
    g.heard(known(1), at(0));
    expect(g.othersAround(at(301)), isFalse);
    g.conversation = const Duration(minutes: 10);
    g.heard(known(1), at(310));
    expect(g.othersAround(at(800)), isTrue);
  });

  test('reset forgets the voices and the trust', () {
    final g = VoiceGate();
    g.heard(owner, at(0));
    g.heard(stranger, at(1));
    g.confirmed(const [], at(2));
    g.reset();
    expect(g.othersAround(at(3)), isFalse);
    expect(g.trusted(at(3)), isFalse);
    expect(g.check(unsure, at(3)), confirm);
  });

  test('confirmOwner clears other voices around and grants trust for unsure/short utterances', () {
    final g = VoiceGate(trust: const Duration(minutes: 10), conversation: const Duration(minutes: 5));
    g.heard(stranger, at(0));
    g.heard(known(1), at(10));
    expect(g.othersAround(at(20)), isTrue);
    expect(g.check(unsure, at(20)), confirm);
    expect(g.check(null, at(20)), ignore);

    g.confirmOwner(at(30));
    expect(g.othersAround(at(30)), isFalse);
    expect(g.trusted(at(30)), isTrue);
    expect(g.check(unsure, at(35)), take3);
    expect(g.check(null, at(35)), take3);
  });
}
