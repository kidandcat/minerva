import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// One paired desktop Minerva server stored on the phone.
class PhoneHostConfig {
  const PhoneHostConfig({
    required this.id,
    required this.name,
    required this.relay,
    required this.key,
  });

  final String id;
  final String name;
  final String relay;
  final String key;

  PhoneHostConfig copyWith({String? name, String? relay, String? key}) => PhoneHostConfig(
        id: id,
        name: name ?? this.name,
        relay: relay ?? this.relay,
        key: key ?? this.key,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'relay': relay,
        'key': key,
      };

  static PhoneHostConfig? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final relay = raw['relay'];
    final key = raw['key'];
    if (relay is! String || relay.isEmpty || key is! String || key.isEmpty) return null;
    final rawId = raw['id'];
    final id = rawId is String && rawId.trim().isNotEmpty ? rawId.trim() : newHostId();
    final rawName = raw['name'];
    final name = rawName is String && rawName.trim().isNotEmpty ? rawName.trim() : 'Minerva';
    return PhoneHostConfig(id: id, name: name, relay: relay, key: key);
  }

  /// Generates a random compact ID for a newly paired host.
  static String newHostId() {
    final r = math.Random.secure();
    return base64Url.encode(List<int>.generate(9, (_) => r.nextInt(256))).replaceAll('=', '');
  }

  @override
  bool operator ==(Object other) =>
      other is PhoneHostConfig && id == other.id && name == other.name && relay == other.relay && key == other.key;

  @override
  int get hashCode => Object.hash(id, name, relay, key);

  @override
  String toString() => 'PhoneHostConfig($id, $name, $relay)';
}

/// Persistence and backward-compatible migration for the phone's paired Minerva servers
/// (`remote.json`).
///
/// Legacy single-host files (`{"relay": ..., "key": ...}`) migrate transparently into a single
/// [PhoneHostConfig] (`id: 'primary'`, `name: 'Minerva'`). Multi-host files are stored as
/// `{"version": 2, "hosts": [...]}`.
abstract final class PhoneHostStore {
  static const currentVersion = 2;
  static const legacyPrimaryId = 'primary';

  /// Parses `remote.json` content (either v2 multi-host or legacy single-host).
  static List<PhoneHostConfig> parse(String raw) {
    if (raw.trim().isEmpty) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const [];
    final hosts = decoded['hosts'];
    if (hosts is List) {
      final seenIds = <String>{};
      final out = <PhoneHostConfig>[];
      for (final item in hosts) {
        final cfg = PhoneHostConfig.fromJson(item);
        if (cfg == null) continue;
        final id = seenIds.contains(cfg.id) ? PhoneHostConfig.newHostId() : cfg.id;
        seenIds.add(id);
        out.add(id == cfg.id ? cfg : PhoneHostConfig(id: id, name: cfg.name, relay: cfg.relay, key: cfg.key));
      }
      return out;
    }
    // Legacy single-host format: {"relay": "...", "key": "..."}.
    final relay = decoded['relay'];
    final key = decoded['key'];
    if (relay is String && relay.isNotEmpty && key is String && key.isNotEmpty) {
      final rawName = decoded['name'];
      final name = rawName is String && rawName.trim().isNotEmpty ? rawName.trim() : 'Minerva';
      return [PhoneHostConfig(id: legacyPrimaryId, name: name, relay: relay, key: key)];
    }
    return const [];
  }

  /// Encodes [hosts] as v2 JSON.
  static String encode(List<PhoneHostConfig> hosts) => jsonEncode({
        'version': currentVersion,
        'hosts': [for (final h in hosts) h.toJson()],
      });

  /// Loads hosts from [file] (empty list when missing).
  static Future<List<PhoneHostConfig>> load(File file) async {
    if (!await file.exists()) return const [];
    return parse(await file.readAsString());
  }

  /// Saves [hosts] to [file], removing the file when empty.
  static Future<void> save(File file, List<PhoneHostConfig> hosts) async {
    if (hosts.isEmpty) {
      if (await file.exists()) await file.delete();
      return;
    }
    await file.writeAsString(encode(hosts));
  }

  /// Picks a clean default display name ("Minerva", "Minerva 2", "Minerva 3", ...).
  static String defaultNameFor(List<PhoneHostConfig> existing, {String base = 'Minerva'}) {
    final used = {for (final h in existing) h.name.trim().toLowerCase()};
    if (!used.contains(base.toLowerCase())) return base;
    for (var i = 2; ; i++) {
      final candidate = '$base $i';
      if (!used.contains(candidate.toLowerCase())) return candidate;
    }
  }

  /// Normalizes a user-provided host label, falling back to [fallback] when blank.
  static String cleanName(String? raw, {required String fallback}) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return fallback;
    return trimmed.length > 40 ? trimmed.substring(0, 40) : trimmed;
  }

  /// Returns whether a host with the same [(relay, key)] is already configured.
  static bool containsPairing(List<PhoneHostConfig> hosts, {required String relay, required String key}) =>
      hosts.any((h) => h.relay == relay && h.key == key);
}
