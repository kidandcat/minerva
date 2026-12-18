import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../app/host_platform.dart';
import 'voice_profile.dart';

/// Another person's voice: the running mean of the embeddings of what they said, learned on its
/// own ([VoiceSpeakers]). Anonymous ("voice 3") until the owner names it, and level 0 (never
/// answered) until the owner gives it another (see `voice_levels.dart`).
class SpeakerProfile {
  SpeakerProfile({
    required this.id,
    required this.mean,
    required this.created,
    required this.lastHeard,
    this.count = 1,
    this.name,
    this.level = 0,
  });

  final int id;
  String? name;
  int level;

  /// Unit length.
  Float32List mean;
  int count;
  final DateTime created;
  DateTime lastHeard;

  /// How the brain and the log call it: its name, or "voice N" until it has one.
  String get label => name ?? 'voice $id';

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'level': level,
        'count': count,
        'created': created.toIso8601String(),
        'last_heard': lastHeard.toIso8601String(),
        'mean': mean,
      };

  static SpeakerProfile fromJson(Map<String, dynamic> m) => SpeakerProfile(
        id: (m['id'] as num).toInt(),
        name: m['name'] as String?,
        level: ((m['level'] as num?)?.toInt() ?? 0).clamp(0, 3),
        count: (m['count'] as num).toInt(),
        created: DateTime.parse(m['created'] as String),
        lastHeard: DateTime.parse(m['last_heard'] as String),
        mean: VoiceProfile.unit(Float32List.fromList([for (final v in m['mean'] as List) (v as num).toDouble()])),
      );
}

/// The voices that are not the owner's, kept apart from each other as they are heard: each clear
/// utterance of another voice (well under the owner's score, long enough to judge) goes to the
/// profile it matches, or starts a new anonymous one. The owner names them and gives each a level
/// later, by voice ("that voice is Ana, level 2", the voice_* tools). Learned on this Mac only
/// (`<dataDir>/voice_speakers.json`, mode 0600; never sent anywhere), from the same embedding model
/// as the owner's [VoiceProfile] (profiles from another model are dropped).
class VoiceSpeakers {
  VoiceSpeakers(this.path, {required this.model});

  final String path;
  final String model;

  /// The same speaker from this score on (as the owner's [VoiceProfile.learnScore]).
  static const matchScore = VoiceProfile.learnScore;

  /// Profiles kept; past it a new voice replaces the anonymous level-0 one heard longest ago
  /// (named ones, and ones with a level, are never dropped on their own).
  static const maxProfiles = 40;

  /// A new utterance weighs at least 1 / [maxWeight], so a profile follows its voice.
  static const maxWeight = VoiceProfile.maxWeight;

  final _all = <SpeakerProfile>[];
  int _nextId = 1;

  /// Every profile, oldest first.
  List<SpeakerProfile> get all => List.unmodifiable(_all);

  /// The profile heard last, or null.
  SpeakerProfile? get last {
    SpeakerProfile? best;
    for (final p in _all) {
      if (best == null || p.lastHeard.isAfter(best.lastHeard)) best = p;
    }
    return best;
  }

  /// Reads the saved profiles (none, unreadable or from another model: starts over).
  Future<void> load() async {
    try {
      final f = File(path);
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (m['model'] != model) return;
      _all
        ..clear()
        ..addAll([for (final p in m['speakers'] as List) SpeakerProfile.fromJson(p as Map<String, dynamic>)]);
      _nextId = (m['next_id'] as num?)?.toInt() ?? 1;
      for (final p in _all) {
        if (p.id >= _nextId) _nextId = p.id + 1;
      }
    } catch (_) {
      _all.clear();
      _nextId = 1;
    }
  }

  /// The profile closest to [embedding] and its score (cosine similarity), or null when there is
  /// none (or it was learned with another embedding size).
  (SpeakerProfile, double)? best(Float32List embedding) {
    if (embedding.isEmpty) return null;
    final e = VoiceProfile.unit(embedding);
    (SpeakerProfile, double)? best;
    for (final p in _all) {
      if (p.mean.length != e.length) continue;
      final s = VoiceProfile.score(p.mean, e);
      if (best == null || s > best.$2) best = (p, s);
    }
    return best;
  }

  /// [p] spoke at [now].
  void heard(SpeakerProfile p, DateTime now) {
    if (now.isAfter(p.lastHeard)) p.lastHeard = now;
    _save();
  }

  /// Learns a clear utterance of another voice: [into] (the profile it matched) follows it, or a
  /// new anonymous profile starts from it. Null when there was no room for a new one.
  SpeakerProfile? learn(Float32List embedding, DateTime now, {SpeakerProfile? into}) {
    final e = VoiceProfile.unit(embedding);
    if (into != null && into.mean.length == e.length) {
      final w = into.count < maxWeight - 1 ? into.count : maxWeight - 1;
      into.mean = VoiceProfile.unit(Float32List.fromList([for (var i = 0; i < e.length; i++) into.mean[i] * w + e[i]]));
      into.count++;
      heard(into, now);
      return into;
    }
    if (_all.length >= maxProfiles) {
      SpeakerProfile? drop;
      for (final p in _all) {
        if (p.name != null || p.level != 0) continue;
        if (drop == null || p.lastHeard.isBefore(drop.lastHeard)) drop = p;
      }
      if (drop == null) return null;
      _all.remove(drop);
    }
    final p = SpeakerProfile(id: _nextId++, mean: e, created: now, lastHeard: now);
    _all.add(p);
    _save();
    return p;
  }

  /// The profile [ref] points to: "last" (the voice heard last), its number ("3", "voice 3",
  /// "voz 3") or its name (case and accents don't matter). Null when there is none.
  SpeakerProfile? find(String ref) {
    final r = _fold(ref.trim());
    if (r.isEmpty) return null;
    if (r == 'last' || r == 'ultima' || r == 'ultimo') return last;
    final n = int.tryParse(r.replaceFirst(RegExp(r'^(voice|voz|#)\s*'), ''));
    if (n != null) return _all.where((p) => p.id == n).firstOrNull;
    return _all.where((p) => p.name != null && _fold(p.name!) == r).firstOrNull;
  }

  /// Names [p] ([name] empty: anonymous again). The error when another profile has that name.
  String? rename(SpeakerProfile p, String name) {
    final n = name.trim();
    if (n.isNotEmpty && _all.any((o) => o != p && o.name != null && _fold(o.name!) == _fold(n))) {
      return 'another voice is already called $n (merge them with voice merge if they are the same person)';
    }
    p.name = n.isEmpty ? null : n;
    _save();
    return null;
  }

  void setLevel(SpeakerProfile p, int level) {
    p.level = level.clamp(0, 3);
    _save();
  }

  /// [from] and [into] are the same person: [into] keeps its name (or takes [from]'s) and its
  /// level, and learns [from]'s samples.
  void merge(SpeakerProfile from, SpeakerProfile into) {
    if (from == into) return;
    if (from.mean.length == into.mean.length) {
      final total = from.count + into.count;
      into.mean = VoiceProfile.unit(Float32List.fromList(
          [for (var i = 0; i < into.mean.length; i++) into.mean[i] * into.count / total + from.mean[i] * from.count / total]));
    }
    into.count += from.count;
    into.name ??= from.name;
    if (from.lastHeard.isAfter(into.lastHeard)) into.lastHeard = from.lastHeard;
    _all.remove(from);
    _save();
  }

  void delete(SpeakerProfile p) {
    _all.remove(p);
    _save();
  }

  /// Forgets every voice (the owner's profile was reset: they were told apart from it).
  Future<void> reset() async {
    _all.clear();
    _nextId = 1;
    await (_saving = _saving.then((_) async {
      final f = File(path);
      if (await f.exists()) await f.delete();
    }));
  }

  Future<void> _saving = Future.value();

  void _save() {
    final json = jsonEncode({'model': model, 'next_id': _nextId, 'speakers': [for (final p in _all) p.toJson()]});
    _saving = _saving.then((_) async {
      try {
        final tmp = File('$path.tmp');
        await tmp.writeAsString(json, flush: true);
        await HostPlatform.restrictFile(tmp.path);
        await tmp.rename(path);
      } catch (_) {
        // Kept in memory; written again with the next change.
      }
    });
  }

  /// Done writing (tests).
  Future<void> get saved => _saving;

  static const _plain = {'á': 'a', 'é': 'e', 'í': 'i', 'ó': 'o', 'ú': 'u', 'ü': 'u', 'ñ': 'n'};

  static String _fold(String s) => s.toLowerCase().split('').map((c) => _plain[c] ?? c).join();
}
