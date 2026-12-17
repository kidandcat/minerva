import 'speaker_id.dart';

/// What to do with something said to Minerva by voice ([VoiceGate.check]): take it at a level,
/// confirm first that it was the owner's (fingerprint or PIN), or ignore it without a word.
enum GateVerdict { take, confirm, ignore }

class GateDecision {
  const GateDecision(this.verdict, [this.level = 0]);

  final GateVerdict verdict;

  /// What the turn may do when [verdict] is take (see `voice_levels.dart`).
  final int level;

  @override
  bool operator ==(Object other) => other is GateDecision && other.verdict == verdict && other.level == level;

  @override
  int get hashCode => Object.hash(verdict, level);

  @override
  String toString() => verdict == GateVerdict.take ? 'take at level $level' : verdict.name;
}

/// One utterance whose voice [SpeakerId.identify] judged.
class VoiceSighting {
  VoiceSighting(this.at, this.identity);

  final DateTime at;
  VoiceIdentity identity;

  /// The owner confirmed it was theirs.
  bool confirmed = false;

  bool get isOwner => confirmed || identity.isOwner;
  bool get isOther => !confirmed && identity.isOther;
  int get level => confirmed ? 3 : identity.level;
}

/// Whether an utterance said by voice is taken, and at which level, or confirmed first as the
/// owner's (Touch ID, the phone's fingerprint or the PIN), or ignored.
///
/// - The owner's voice → level 3, never asked for a fingerprint.
/// - Another person's voice → their profile's level (an unknown voice: 0); level 0 is ignored
///   without a word. A turn that needs more than its level asks for the fingerprint then (the
///   tools check it), not here.
/// - Unsure (maybe the owner from far away or with a cold) → confirmed first; once confirmed the
///   owner is trusted for [trust] for unsure voices, but only while nobody else was heard in the
///   last [conversation] (the wake word timeout): with other people around, every unsure order is
///   confirmed. An unsure utterance with a mixed stretch (`mixedWith != null`) is always confirmed.
/// - Too short to judge ("sí", "para") → with other voices heard in the last [conversation], the
///   least-trusted level among them (and the owner's, if heard): it could be anyone's; alone, taken
///   at level 3 when the owner was heard in the last [recentOwner] or is trusted, else confirmed.
///
/// It does not cover what does not come by voice (Telegram, the phone app, the screens: level 3)
/// nor a recording of the owner's voice: speaker verification has no liveness check.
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
  VoiceSighting heard(VoiceIdentity identity, DateTime now) {
    final s = VoiceSighting(now, identity);
    _seen.add(s);
    _prune(now);
    return s;
  }

  /// Someone other than the owner was heard in the last [conversation].
  bool othersAround(DateTime now) => _seen.any((s) => s.isOther && now.difference(s.at) <= conversation);

  /// A confirmation is still good.
  bool trusted(DateTime now) {
    final t = _trustedUntil;
    return t != null && now.isBefore(t);
  }

  /// What to do with an utterance whose speaker is [identity] (null: too short to judge).
  GateDecision check(VoiceIdentity? identity, DateTime now) {
    if (identity == null) return _short(now);
    return switch (identity.kind) {
      SpeakerKind.owner => const GateDecision(GateVerdict.take, 3),
      SpeakerKind.known || SpeakerKind.unknown =>
        identity.level > 0 ? GateDecision(GateVerdict.take, identity.level) : const GateDecision(GateVerdict.ignore),
      SpeakerKind.unsure => identity.mixedWith == null && trusted(now) && !othersAround(now)
          ? const GateDecision(GateVerdict.take, 3)
          : const GateDecision(GateVerdict.confirm),
    };
  }

  GateDecision _short(DateTime now) {
    final recent = _seen.where((s) => now.difference(s.at) <= conversation).toList();
    if (recent.any((s) => s.isOther)) {
      var level = 3;
      for (final s in recent) {
        if (s.isOther || s.isOwner) level = level < s.level ? level : s.level;
      }
      return level > 0 ? GateDecision(GateVerdict.take, level) : const GateDecision(GateVerdict.ignore);
    }
    final owner = _seen.any((s) => s.isOwner && now.difference(s.at) <= recentOwner);
    return trusted(now) || owner ? const GateDecision(GateVerdict.take, 3) : const GateDecision(GateVerdict.confirm);
  }

  /// The owner confirmed the utterances of [sightings] were theirs: they count as the owner's
  /// (not another voice in the room), and the owner is trusted for [trust] (unsure voices only).
  void confirmed(Iterable<VoiceSighting> sightings, DateTime now) {
    for (final s in sightings) {
      s.confirmed = true;
    }
    _trustedUntil = now.add(trust);
  }

  /// Explicitly confirms the owner (e.g. from the blue-mode fingerprint button): clears recent
  /// foreign-voice sightings so automatic wake-word mode can turn off and trusts the owner for [trust].
  void confirmOwner(DateTime now) {
    _prune(now);
    _seen.removeWhere((s) => s.isOther);
    _trustedUntil = now.add(trust);
  }

  /// Clears recent foreign-voice sightings so automatic wake-word (blue) mode can exit
  /// immediately without granting extra owner trust.
  void clearOthers(DateTime now) {
    _prune(now);
    _seen.removeWhere((s) => s.isOther);
  }

  /// Forgets every voice and confirmation (the profile was reset).
  void reset() {
    _seen.clear();
    _trustedUntil = null;
  }

  void _prune(DateTime now) {
    final keep = conversation > recentOwner ? conversation : recentOwner;
    _seen.removeWhere((s) => now.difference(s.at) > keep);
  }
}
