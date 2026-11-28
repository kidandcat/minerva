import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/voice_gate.dart';
import 'package:minerva/voice/voice_profile.dart';

void main() {
  final t0 = DateTime(2026, 11, 28, 20);
  DateTime at(int seconds) => t0.add(Duration(seconds: seconds));

  test('the owner alone is taken; unsure or another voice alone is confirmed first', () {
    final g = VoiceGate();
    expect(g.check(VoiceMatch.owner, t0), GateVerdict.take);
    expect(g.check(VoiceMatch.unsure, t0), GateVerdict.confirm);
    expect(g.check(VoiceMatch.foreign, t0), GateVerdict.confirm);
  });

  test('a stranger alone keeps being asked: their own voice is not a conversation', () {
    final g = VoiceGate();
    for (var i = 0; i < 4; i++) {
      g.heard(VoiceMatch.foreign, at(i * 10));
      expect(g.several(at(i * 10)), isFalse);
      expect(g.check(VoiceMatch.foreign, at(i * 10)), GateVerdict.confirm);
    }
  });

  test('the owner and another voice in the conversation window: unsure voices are taken, the other voice is not', () {
    final g = VoiceGate(conversation: const Duration(minutes: 5));
    g.heard(VoiceMatch.owner, at(0));
    g.heard(VoiceMatch.foreign, at(30));
    expect(g.several(at(30)), isTrue);
    // A guest right after the owner is still a guest (audit S9).
    expect(g.check(VoiceMatch.foreign, at(30)), GateVerdict.confirm);
    expect(g.check(VoiceMatch.unsure, at(60)), GateVerdict.take);
    // Five minutes after the owner last spoke, the other voice is alone again.
    expect(g.several(at(301)), isFalse);
    expect(g.check(VoiceMatch.unsure, at(301)), GateVerdict.confirm);
    // The window follows the wake word timeout.
    g.conversation = const Duration(minutes: 10);
    g.heard(VoiceMatch.owner, at(310));
    expect(g.several(at(320)), isTrue);
  });

  test('unsure voices are not "another person"', () {
    final g = VoiceGate();
    g.heard(VoiceMatch.owner, at(0));
    g.heard(VoiceMatch.unsure, at(10));
    expect(g.several(at(10)), isFalse);
    expect(g.check(VoiceMatch.unsure, at(10)), GateVerdict.confirm);
  });

  test('a confirmation is trusted for a while, and its utterances count as the owner', () {
    final g = VoiceGate(trust: const Duration(minutes: 10));
    final s = g.heard(VoiceMatch.foreign, at(0));
    expect(g.check(VoiceMatch.foreign, at(0)), GateVerdict.confirm);
    g.confirmed([s], at(5));
    expect(s.match, VoiceMatch.owner);
    expect(g.foreignAround(at(5)), isFalse);
    expect(g.trusted(at(5)), isTrue);
    expect(g.check(VoiceMatch.unsure, at(300)), GateVerdict.take);
    expect(g.check(null, at(500)), GateVerdict.take);
    expect(g.check(VoiceMatch.unsure, at(604)), GateVerdict.take);
    expect(g.check(VoiceMatch.unsure, at(606)), GateVerdict.confirm);
    // The trust is not for another voice.
    expect(g.check(VoiceMatch.foreign, at(300)), GateVerdict.confirm);
  });

  test('too short to judge: taken when the owner spoke lately, else confirmed', () {
    final g = VoiceGate(recentOwner: const Duration(minutes: 2));
    expect(g.check(null, at(0)), GateVerdict.confirm);
    g.heard(VoiceMatch.owner, at(0));
    expect(g.check(null, at(60)), GateVerdict.take);
    expect(g.check(null, at(121)), GateVerdict.confirm);
  });

  test('reset forgets the voices and the trust', () {
    final g = VoiceGate();
    g.heard(VoiceMatch.owner, at(0));
    g.heard(VoiceMatch.foreign, at(1));
    g.confirmed(const [], at(2));
    g.reset();
    expect(g.several(at(3)), isFalse);
    expect(g.trusted(at(3)), isFalse);
    expect(g.check(VoiceMatch.unsure, at(3)), GateVerdict.confirm);
  });
}
