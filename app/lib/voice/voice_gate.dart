import 'voice_profile.dart';

/// What to do with something said to Minerva by voice ([VoiceGate.check]).
enum GateVerdict { take, confirm }

/// One utterance whose voice [VoiceProfile.hear] judged.
class VoiceSighting {
  VoiceSighting(this.at, this.match);

  final DateTime at;
  VoiceMatch match;
}

/// Whether an order said by voice is taken at once or first confirmed as the owner's (Touch ID,
/// the phone's fingerprint or the PIN), when the voice profile is not sure it is theirs.
///
/// An order in another voice than the owner's is always confirmed first, whoever else is in the
/// room: a guest speaking right after the owner is still a guest. An unsure one (the owner from
/// far away or with a cold) is confirmed only while no other person is around: when the owner and
/// another voice were both heard in the last [conversation] (the wake word timeout), people are
/// talking to each other and an unsure voice is likelier the owner's. Once confirmed, the owner is
/// trusted for [trust] for unsure voices, so they are not asked again on every phrase (never for
/// another voice); an utterance too short to judge ("sí", "para") is taken when the owner's voice
/// was heard in the last [recentOwner] or while trusted, else confirmed too.
///
/// It does not cover what does not come by voice (Telegram, the phone's display) nor a recording of
/// the owner's voice: speaker verification has no liveness check.
class VoiceGate {
  VoiceGate({
    this.conversation = const Duration(minutes: 5),
    this.trust = const Duration(minutes: 10),
    this.recentOwner = const Duration(minutes: 2),
  });

  /// How long a voice counts as being around after it last spoke.
  Duration conversation;
  final Duration trust;
  final Duration recentOwner;

  final _seen = <VoiceSighting>[];
  DateTime? _trustedUntil;

  /// Records a judged utterance (every one, also those the wake word drops: they are voices in
  /// the room all the same).
  VoiceSighting heard(VoiceMatch match, DateTime now) {
    final s = VoiceSighting(now, match);
    _seen.add(s);
    _prune(now);
    return s;
  }

  /// The owner and another voice were both heard in the last [conversation].
  bool several(DateTime now) => _within(VoiceMatch.owner, conversation, now) && foreignAround(now);

  /// Another voice was heard in the last [conversation].
  bool foreignAround(DateTime now) => _within(VoiceMatch.foreign, conversation, now);

  /// A confirmation is still good.
  bool trusted(DateTime now) {
    final t = _trustedUntil;
    return t != null && now.isBefore(t);
  }

  /// Whether to take an utterance whose voice was judged [match] (null: too short to judge) or
  /// to confirm it first.
  GateVerdict check(VoiceMatch? match, DateTime now) {
    return switch (match) {
      VoiceMatch.owner => GateVerdict.take,
      VoiceMatch.foreign => GateVerdict.confirm,
      VoiceMatch.unsure when several(now) || trusted(now) => GateVerdict.take,
      null when trusted(now) || _within(VoiceMatch.owner, recentOwner, now) => GateVerdict.take,
      _ => GateVerdict.confirm,
    };
  }

  /// The owner confirmed the utterances of [sightings] were theirs: they count as the owner's
  /// (not another voice in the room), and the owner is trusted for [trust] (unsure voices only).
  void confirmed(Iterable<VoiceSighting> sightings, DateTime now) {
    for (final s in sightings) {
      s.match = VoiceMatch.owner;
    }
    _trustedUntil = now.add(trust);
  }

  /// Forgets every voice and confirmation (the profile was reset).
  void reset() {
    _seen.clear();
    _trustedUntil = null;
  }

  bool _within(VoiceMatch match, Duration d, DateTime now) =>
      _seen.any((s) => s.match == match && now.difference(s.at) <= d);

  void _prune(DateTime now) {
    final keep = conversation > recentOwner ? conversation : recentOwner;
    _seen.removeWhere((s) => now.difference(s.at) > keep);
  }
}
