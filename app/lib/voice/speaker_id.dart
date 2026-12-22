import 'dart:typed_data';

import 'voice_profile.dart';
import 'voice_speakers.dart';

/// Who said something, as [SpeakerId.identify] tells it.
enum SpeakerKind {
  /// The owner's voice (≥ [VoiceProfile.learnScore]): level 3.
  owner,

  /// Maybe the owner (between [VoiceProfile.foreignScore] and [VoiceProfile.learnScore]) and no
  /// other profile matches: nothing until the owner confirms (fingerprint or PIN).
  unsure,

  /// Another person's profile matched: its level.
  known,

  /// Clearly not the owner, and no profile matches: level 0.
  unknown,
}

/// The speaker of an utterance and what they may do (see `voice_levels.dart`).
class VoiceIdentity {
  const VoiceIdentity(this.kind, {required this.level, required this.score, required this.ownerScore, this.profile, this.mixedWith});

  final SpeakerKind kind;

  /// 0..3; an unsure voice is 0 until confirmed.
  final int level;

  /// The score of the verdict: of [profile] for a known voice, else of the owner's profile.
  final double score;

  /// How close the least-trusted stretch was to the owner's voice, for the orb's gauge.
  final double ownerScore;

  /// The other person's profile (a known voice, or a new one just started from an unknown voice).
  final SpeakerProfile? profile;

  /// The utterance had more than one voice: who else spoke in it (the verdict is the
  /// least-trusted one's).
  final String? mixedWith;

  bool get isOwner => kind == SpeakerKind.owner;

  /// Not the owner (a known or unknown voice), as opposed to the owner or maybe the owner.
  bool get isOther => kind == SpeakerKind.known || kind == SpeakerKind.unknown;

  /// How the brain and the log call the speaker.
  String get label => switch (kind) {
        SpeakerKind.owner || SpeakerKind.unsure => 'owner',
        _ => profile?.label ?? 'unknown voice',
      };

  /// The owner's verdict of [VoiceProfile.hear], for what only knows about the owner's voice.
  VoiceMatch get match => switch (kind) {
        SpeakerKind.owner => VoiceMatch.owner,
        SpeakerKind.unsure => VoiceMatch.unsure,
        _ => VoiceMatch.foreign,
      };

  @override
  String toString() => '${kind.name} $label, level $level, ${score.toStringAsFixed(2)}'
      '${mixedWith == null ? '' : ', mixed with $mixedWith'}';
}

/// Tells who spoke an utterance from its voice: the owner's [VoiceProfile] against the other
/// people's [VoiceSpeakers], over the whole utterance and over each stretch of it
/// ([Utterance.windows]), so a request spoken by someone else after the owner's "Minerva" is not
/// the owner's: an utterance with more than one voice gets the least-trusted one's level.
///
/// Short utterances (< [VoiceProfile.learnSeconds]) and 1.5 s stretches score lower than full
/// utterances even for the owner: they count as clearly foreign only below [shortForeignScore] /
/// [windowForeignScore] (or when matching another person's profile). An isolated unknown stretch
/// inside a longer owner utterance asks for confirmation (`unsure`) instead of triggering the
/// foreign-speaker mode.
///
/// Thresholds were calibrated across 10 natural voices (Spanish and English) with 3D-Speaker CAM++
/// cleanly and with -10 dB competing speech:
/// - [windowForeignScore] (`0.28`) catches mixed-speaker intrusions while staying well below
///   same-speaker 1.5 s stretches.
/// - [shortForeignScore] (`0.30`) reduces false confirmation prompts on short 1.0–1.5 s unknown
///   voices without rejecting quiet same-speaker clips.
/// - [bargeInMinSeconds] (`0.55`) / [bargeInMatchScore] (`0.52`) / [bargeInForeignScore] (`0.30`)
///   verify live mid-speech barge-in probes (`< 1%` FAR across voices, `~94%` owner recall by
///   0.8 s, `100%` by >= 1.0 s) without mutating any profile or granting tool permissions.
/// - [ambiguousMargin] (`0.06`) prevents near-ties between the owner and a close competing profile
///   (scoring >= [VoiceProfile.foreignScore]) from auto-classifying as [SpeakerKind.owner].
abstract final class SpeakerId {
  static const windowForeignScore = 0.28;
  static const shortForeignScore = 0.30;
  static const bargeInMinSeconds = 0.55;
  static const bargeInMatchScore = 0.52;
  static const bargeInForeignScore = 0.30;
  static const ambiguousMargin = 0.06;

  /// Judges an utterance ([voice]: the embedding of its [seconds] of speech; [windows]: of its
  /// stretches) and, when [learn] is true, learns from it: the owner's profile while enrolling or
  /// from a clear utterance of theirs alone, another person's profile from a clear one of theirs
  /// alone, or a new anonymous profile from a clear, long enough utterance of a voice no profile
  /// matches. When [learn] is false (for example, speech heard over active TTS playback that may
  /// carry residual echo), no profile is created, updated, or touched. Null when it can't judge
  /// (the owner's profile not enrolled yet, too short).
  static VoiceIdentity? identify({
    required VoiceProfile owner,
    required VoiceSpeakers others,
    required Float32List voice,
    List<Float32List> windows = const [],
    required double seconds,
    required DateTime now,
    VoiceChannel channel = VoiceChannel.mac,
    bool learn = true,
  }) {
    if (!learn && !owner.ready) return null;
    owner.hear(voice, seconds, learn: false, channel: channel);
    final ownerScore = owner.lastScore;
    if (ownerScore == null) return null;
    final wholeForeign = seconds < VoiceProfile.learnSeconds ? shortForeignScore : VoiceProfile.foreignScore;
    final whole = _judge(ownerScore, others.best(voice), wholeForeign);
    // The stretches where someone other than the whole utterance's speaker spoke.
    final odd = <_Piece>[];
    for (final w in windows) {
      final s = owner.scoreOf(w, channel: channel);
      if (s == null) continue;
      final p = _judge(s, others.best(w), windowForeignScore);
      if (p.kind == SpeakerKind.unsure) continue;
      if (p.kind == whole.kind && p.profile == whole.profile) continue;
      if (p.kind == SpeakerKind.owner && whole.kind == SpeakerKind.unsure) continue;
      odd.add(p);
    }
    if (odd.isNotEmpty) {
      // One isolated low-scoring unknown stretch in a longer owner utterance (a cough, pause
      // artifact, or echo-canceller dip) asks for confirmation rather than triggering foreign mode.
      if (whole.kind == SpeakerKind.owner &&
          windows.length >= 3 &&
          odd.length == 1 &&
          odd.single.kind == SpeakerKind.unknown) {
        final w = odd.single;
        return VoiceIdentity(
          SpeakerKind.unsure,
          level: 0,
          score: w.ownerScore,
          ownerScore: w.ownerScore,
          mixedWith: 'unclear stretch',
        );
      }
      // Mixed: the least-trusted voice decides (an unsure whole is the owner's at best).
      final pieces = [whole, ...odd]..sort((a, b) => a.rank.compareTo(b.rank));
      final worst = pieces.first;
      final rest = {for (final p in pieces.skip(1)) p.label}..remove(worst.label);
      if (learn) {
        for (final p in pieces) {
          if (p.profile != null) others.heard(p.profile!, now);
        }
      }
      return VoiceIdentity(worst.kind,
          level: worst.level,
          score: worst.score,
          ownerScore: worst.ownerScore,
          profile: worst.profile,
          mixedWith: rest.isEmpty ? 'another stretch of the same voice' : rest.join(', '));
    }
    var profile = whole.profile;
    if (learn) {
      switch (whole.kind) {
        case SpeakerKind.owner:
          owner.learnFrom(voice, seconds, channel: channel);
        case SpeakerKind.known:
          if (seconds >= VoiceProfile.learnSeconds) {
            others.learn(voice, now, into: profile);
          } else {
            others.heard(profile!, now);
          }
        case SpeakerKind.unknown:
          if (seconds >= VoiceProfile.learnSeconds) profile = others.learn(voice, now);
        case SpeakerKind.unsure:
          break;
      }
    }
    return VoiceIdentity(whole.kind,
        level: profile?.level ?? whole.level, score: whole.score, ownerScore: ownerScore, profile: profile);
  }

  /// Side-effect-free speaker check for mid-speech barge-in probes ([SpeechVoice]).
  ///
  /// Uses [bargeInMatchScore] for owner and known-speaker matches so authorized voices can cut in
  /// promptly after [bargeInMinSeconds] of speech, while keeping unknown/level-0 voices from
  /// interrupting active playback. Never enrolls, updates, or touches any profile.
  static VoiceIdentity? identifyBargeIn({
    required VoiceProfile owner,
    required VoiceSpeakers others,
    required Float32List voice,
    required double seconds,
    VoiceChannel channel = VoiceChannel.mac,
  }) {
    if (!owner.ready || seconds < bargeInMinSeconds || voice.isEmpty) return null;
    final ownerScore = owner.scoreOf(voice, channel: channel);
    if (ownerScore == null) return null;
    final foreign = seconds < VoiceProfile.learnSeconds ? bargeInForeignScore : VoiceProfile.foreignScore;
    final piece = _judge(
      ownerScore,
      others.best(voice),
      foreign,
      matchScore: bargeInMatchScore,
      otherMatchScore: bargeInMatchScore,
    );
    return VoiceIdentity(
      piece.kind,
      level: piece.profile?.level ?? piece.level,
      score: piece.score,
      ownerScore: ownerScore,
      profile: piece.profile,
    );
  }

  static _Piece _judge(
    double ownerScore,
    (SpeakerProfile, double)? best,
    double foreign, {
    double matchScore = VoiceProfile.learnScore,
    double otherMatchScore = VoiceSpeakers.matchScore,
  }) {
    if (best != null && best.$2 >= otherMatchScore && best.$2 > ownerScore) {
      return _Piece(SpeakerKind.known, best.$1.level, best.$2, ownerScore, best.$1);
    }
    if (ownerScore >= matchScore) {
      if (best != null &&
          best.$2 >= VoiceProfile.foreignScore &&
          ownerScore - best.$2 < ambiguousMargin) {
        return _Piece(SpeakerKind.unsure, 0, ownerScore, ownerScore);
      }
      return _Piece(SpeakerKind.owner, 3, ownerScore, ownerScore);
    }
    if (ownerScore < foreign) return _Piece(SpeakerKind.unknown, 0, ownerScore, ownerScore);
    return _Piece(SpeakerKind.unsure, 0, ownerScore, ownerScore);
  }
}

class _Piece {
  _Piece(this.kind, this.level, this.score, this.ownerScore, [this.profile]);

  final SpeakerKind kind;
  final int level;
  final double score;
  final double ownerScore;
  final SpeakerProfile? profile;

  String get label => switch (kind) {
        SpeakerKind.owner || SpeakerKind.unsure => 'owner',
        _ => profile?.label ?? 'unknown voice',
      };

  /// Least trusted first: by level, an unsure voice (level 0 until confirmed) after the others of
  /// its level and before the owner.
  double get rank => switch (kind) {
        SpeakerKind.owner => 3.5,
        SpeakerKind.unsure => 2.9,
        _ => level.toDouble(),
      };
}
