import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../app/host_platform.dart';

/// How an utterance's voice compares with the owner's ([VoiceProfile.hear]).
enum VoiceMatch { owner, unsure, foreign }

/// Which microphone path captured an utterance.
enum VoiceChannel { mac, phone }

/// The owner's voice: the running mean of the speaker embeddings of what they say to Minerva,
/// learned on this Mac only (`<dataDir>/voice_profile.json`, mode 0600; never sent anywhere).
///
/// The first [enrollSamples] long utterances enroll it (each like the ones before); after that it
/// keeps learning only from utterances that clearly match, so other voices don't pollute it, and
/// it follows the owner's voice from day to day: a new utterance weighs at least 1 / [maxWeight].
/// Phone utterances keep a separate channel mean (once [channelReadySamples] verified phone
/// samples are collected), so the phone's voice-communication audio path does not drift the Mac
/// profile or get penalized by it.
/// Scores are cosine similarities of 3D-Speaker CAM++ (VoxCeleb) embeddings.
class VoiceProfile {
  VoiceProfile(this.path, {required this.model});

  final String path;

  /// The embedding model the profile was learned with; one from another model is dropped.
  final String model;

  static const enrollSamples = 5;
  static const channelReadySamples = 3;
  static const maxWeight = 50;

  /// Shorter utterances are not judged (their embeddings are unreliable), nor learned from
  /// unless this long.
  static const minSeconds = 1.0;
  static const learnSeconds = 1.5;

  /// The owner from this score, learned from; a foreign voice below [foreignScore]; unsure between.
  static const learnScore = 0.55;
  static const foreignScore = 0.40;

  /// While enrolling, a sample this far from the ones before is skipped.
  static const enrollScore = 0.45;

  Float32List? _mean;
  int _count = 0;
  Float32List? _phoneMean;
  int _phoneCount = 0;

  /// Utterances learned from so far on the Mac profile.
  int get samples => _count;

  /// Utterances learned from so far on the phone profile.
  int get phoneSamples => _phoneCount;

  /// The score of the last utterance [hear] judged, or null when it could not judge it (not
  /// [ready], too short, no embedding).
  double? lastScore;

  /// Enrolled: it can tell the owner from others.
  bool get ready => _count >= enrollSamples && _mean != null;

  /// Whether the phone channel has enough verified owner samples to assist phone matching.
  bool get phoneReady => _phoneCount >= channelReadySamples && _phoneMean != null;

  /// Reads the saved profile (none, unreadable or from another model: starts over).
  Future<void> load() async {
    try {
      final f = File(path);
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (m['model'] != model) return;
      final mean = [for (final v in m['mean'] as List) (v as num).toDouble()];
      _mean = _unit(Float32List.fromList(mean));
      _count = (m['count'] as num).toInt();
      _phoneMean = null;
      _phoneCount = 0;
      final phone = m['phone'];
      if (phone is Map && _mean != null) {
        try {
          final pCount = (phone['count'] as num?)?.toInt() ?? 0;
          final pMeanList = phone['mean'];
          if (pCount > 0 && pMeanList is List && pMeanList.length == _mean!.length) {
            final pMean = [for (final v in pMeanList) (v as num).toDouble()];
            _phoneMean = _unit(Float32List.fromList(pMean));
            _phoneCount = pCount;
          }
        } catch (_) {
          _phoneMean = null;
          _phoneCount = 0;
        }
      }
    } catch (_) {
      _mean = null;
      _count = 0;
      _phoneMean = null;
      _phoneCount = 0;
    }
  }

  /// Forgets the owner's voice: the next utterances enroll it again.
  Future<void> reset() async {
    _mean = null;
    _count = 0;
    _phoneMean = null;
    _phoneCount = 0;
    await (_saving = _saving.then((_) async {
      final f = File(path);
      if (await f.exists()) await f.delete();
    }));
  }

  /// Judges an utterance ([embedding] of [seconds] of speech) and learns from it while enrolling
  /// or, with [learn], when it clearly is the owner (without it, [learnFrom] does that once the
  /// whole utterance is known to be theirs alone). Unsure while not [ready].
  VoiceMatch hear(
    Float32List embedding,
    double seconds, {
    bool learn = true,
    VoiceChannel channel = VoiceChannel.mac,
  }) {
    lastScore = null;
    if (seconds < minSeconds || embedding.isEmpty) return VoiceMatch.unsure;
    final e = _unit(embedding);
    final mean = _mean;
    if (mean != null && mean.length != e.length) return VoiceMatch.unsure;
    if (!ready) {
      if (seconds >= learnSeconds && (mean == null || score(mean, e) >= enrollScore)) _learn(e);
      return VoiceMatch.unsure;
    }
    final s = scoreOf(e, channel: channel);
    if (s == null) return VoiceMatch.unsure;
    lastScore = s;
    if (s < foreignScore) return VoiceMatch.foreign;
    if (s < learnScore) return VoiceMatch.unsure;
    if (learn && seconds >= learnSeconds) _learnChannel(e, channel);
    return VoiceMatch.owner;
  }

  /// How close [embedding] (a stretch of an utterance) is to the owner's voice, without learning
  /// from it; null while not [ready]. On [VoiceChannel.phone], once [phoneReady], scores against
  /// both the Mac and phone means and takes the higher similarity.
  double? scoreOf(Float32List embedding, {VoiceChannel channel = VoiceChannel.mac}) {
    final mean = _mean;
    if (!ready || embedding.isEmpty || mean!.length != embedding.length) return null;
    final e = _unit(embedding);
    final mac = score(mean, e);
    final phoneMean = _phoneMean;
    if (channel == VoiceChannel.phone && phoneReady && phoneMean != null && phoneMean.length == e.length) {
      return math.max(mac, score(phoneMean, e));
    }
    return mac;
  }

  /// Learns from an utterance [hear] judged the owner's without learning from it.
  void learnFrom(Float32List embedding, double seconds, {VoiceChannel channel = VoiceChannel.mac}) {
    final s = scoreOf(embedding, channel: channel);
    if (s != null && s >= learnScore && seconds >= learnSeconds) _learnChannel(_unit(embedding), channel);
  }

  /// Learns from an utterance [hear] did not take as the owner's (unsure or foreign) but the owner
  /// confirmed was theirs (Touch ID, the phone's fingerprint or the PIN), so the profile follows
  /// their voice where it drifted (a cold, another room, the phone's mic). Only once [ready]: while
  /// enrolling, [hear] already learns from every long utterance.
  void confirmed(Float32List embedding, double seconds, {VoiceChannel channel = VoiceChannel.mac}) {
    final mean = _mean;
    if (!ready || seconds < learnSeconds || embedding.isEmpty || mean!.length != embedding.length) return;
    final e = _unit(embedding);
    final s = scoreOf(e, channel: channel);
    if (s != null && s >= learnScore) return; // [hear] learned it already
    _learnChannel(e, channel);
  }

  /// [score] as how sure Minerva is that the voice is the owner's, 0..1, for the orb's gauge: a
  /// third per verdict, so [foreignScore] is 1/3 and [learnScore] 2/3 (from [confidentScore] on,
  /// all of it; from [hopelessScore] down, none).
  static double confidence(double score) {
    if (score < foreignScore) {
      return ((score - hopelessScore) / (foreignScore - hopelessScore)).clamp(0.0, 1.0) / 3;
    }
    if (score < learnScore) return (1 + (score - foreignScore) / (learnScore - foreignScore)) / 3;
    return (2 + ((score - learnScore) / (confidentScore - learnScore)).clamp(0.0, 1.0)) / 3;
  }

  static const hopelessScore = 0.10;
  static const confidentScore = 0.80;

  /// Cosine similarity of two unit vectors.
  static double score(Float32List a, Float32List b) {
    var s = 0.0;
    for (var i = 0; i < a.length; i++) {
      s += a[i] * b[i];
    }
    return s;
  }

  static Float32List _blendMean(Float32List? current, int count, Float32List sample) {
    if (current == null || current.length != sample.length) return sample;
    final w = math.min(count, maxWeight - 1);
    return _unit(Float32List.fromList([for (var i = 0; i < sample.length; i++) current[i] * w + sample[i]]));
  }

  void _learn(Float32List e) => _learnChannel(e, VoiceChannel.mac);

  void _learnChannel(Float32List e, VoiceChannel channel) {
    if (channel == VoiceChannel.phone) {
      _phoneMean = _blendMean(_phoneMean, _phoneCount, e);
      _phoneCount++;
    } else {
      _mean = _blendMean(_mean, _count, e);
      _count++;
    }
    _save();
  }

  Future<void> _saving = Future.value();

  void _save() {
    final json = jsonEncode({
      'model': model,
      'count': _count,
      'updated': DateTime.now().toIso8601String(),
      'mean': _mean,
      if (_phoneMean != null && _phoneCount > 0) 'phone': {'count': _phoneCount, 'mean': _phoneMean},
    });
    _saving = _saving.then((_) async {
      try {
        final tmp = File('$path.tmp');
        await tmp.writeAsString(json, flush: true);
        await HostPlatform.restrictFile(tmp.path);
        await tmp.rename(path);
      } catch (_) {
        // Kept in memory; written again with the next sample.
      }
    });
  }

  /// Done writing (tests).
  Future<void> get saved => _saving;

  static Float32List _unit(Float32List v) => unit(v);

  /// [v] scaled to length 1 (as it is when it is all zeros).
  static Float32List unit(Float32List v) {
    var n = 0.0;
    for (final x in v) {
      n += x * x;
    }
    n = math.sqrt(n);
    if (n == 0) return v;
    return Float32List.fromList([for (final x in v) x / n]);
  }
}
