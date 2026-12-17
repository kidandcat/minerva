import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/phone_hosts.dart';

void main() {
  test('migrates legacy single-host remote.json transparently into one PhoneHostConfig', () {
    final legacy = jsonEncode({'relay': 'wss://minerva.kidandcat.com', 'key': 'a' * 43});
    final hosts = PhoneHostStore.parse(legacy);
    expect(hosts, hasLength(1));
    expect(hosts.single.id, PhoneHostStore.legacyPrimaryId);
    expect(hosts.single.name, 'Minerva');
    expect(hosts.single.relay, 'wss://minerva.kidandcat.com');
    expect(hosts.single.key, 'a' * 43);
  });

  test('round-trips v2 multi-host configuration preserving order, names and keys', () async {
    final dir = await Directory.systemTemp.createTemp('minerva-hosts-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/remote.json');

    final hosts = [
      PhoneHostConfig(id: 'home', name: 'Mac Casa', relay: 'wss://relay.example', key: 'k' * 43),
      PhoneHostConfig(id: 'office', name: 'Mac Oficina', relay: 'wss://relay.example', key: 'm' * 43),
      PhoneHostConfig(id: 'lab', name: 'Linux Lab', relay: 'wss://other.example', key: 'n' * 43),
    ];
    await PhoneHostStore.save(file, hosts);
    final loaded = await PhoneHostStore.load(file);
    expect(loaded, hosts);

    // Saving an empty host list deletes remote.json.
    await PhoneHostStore.save(file, const []);
    expect(await file.exists(), isFalse);
    expect(await PhoneHostStore.load(file), isEmpty);
  });

  test('handles malformed entries, duplicate IDs, default naming and duplicate pairing detection', () {
    final raw = jsonEncode({
      'version': 2,
      'hosts': [
        {'id': 'dup', 'name': 'Mac 1', 'relay': 'wss://r', 'key': 'a' * 43},
        {'id': 'dup', 'name': '   ', 'relay': 'wss://r', 'key': 'b' * 43},
        {'id': 'bad', 'name': 'Missing key', 'relay': 'wss://r'},
      ],
    });
    final parsed = PhoneHostStore.parse(raw);
    expect(parsed, hasLength(2));
    expect(parsed[0].id, 'dup');
    expect(parsed[1].id, isNot('dup'));
    expect(parsed[1].name, 'Minerva');

    expect(PhoneHostStore.defaultNameFor(const []), 'Minerva');
    expect(
      PhoneHostStore.defaultNameFor([
        PhoneHostConfig(id: '1', name: 'Minerva', relay: 'wss://r', key: 'a' * 43),
      ]),
      'Minerva 2',
    );
    expect(
      PhoneHostStore.defaultNameFor([
        PhoneHostConfig(id: '1', name: 'minerva', relay: 'wss://r', key: 'a' * 43),
        PhoneHostConfig(id: '2', name: 'Minerva 2', relay: 'wss://r', key: 'b' * 43),
      ]),
      'Minerva 3',
    );

    expect(PhoneHostStore.containsPairing(parsed, relay: 'wss://r', key: 'a' * 43), isTrue);
    expect(PhoneHostStore.containsPairing(parsed, relay: 'wss://r', key: 'c' * 43), isFalse);
  });

  test('persists primary Minerva selection, defaults to first host, and normalizes duplicates', () async {
    final dir = await Directory.systemTemp.createTemp('minerva-hosts-primary-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/remote.json');

    final hosts = [
      PhoneHostConfig(id: 'home', name: 'Mac Casa', relay: 'wss://relay.example', key: 'k' * 43),
      PhoneHostConfig(id: 'office', name: 'Mac Oficina', relay: 'wss://relay.example', key: 'm' * 43),
      PhoneHostConfig(id: 'lab', name: 'Linux Lab', relay: 'wss://other.example', key: 'n' * 43),
    ];

    // Default primary when none explicitly marked is the first paired host.
    expect(PhoneHostStore.primaryHostId(const []), isNull);
    expect(PhoneHostStore.primaryHostId(hosts), 'home');

    // Marking office as primary clears others and persists across save/load.
    final updated = PhoneHostStore.setPrimary(hosts, 'office');
    expect(updated[0].primary, isFalse);
    expect(updated[1].primary, isTrue);
    expect(updated[2].primary, isFalse);
    expect(PhoneHostStore.primaryHostId(updated), 'office');

    await PhoneHostStore.save(file, updated);
    final loaded = await PhoneHostStore.load(file);
    expect(loaded, updated);
    expect(PhoneHostStore.primaryHostId(loaded), 'office');

    // Unknown ID leaves list unchanged.
    expect(PhoneHostStore.setPrimary(updated, 'missing'), updated);

    // Duplicate primary flags normalize so only the first stays primary.
    final dupRaw = jsonEncode({
      'version': 2,
      'hosts': [
        {'id': 'a', 'name': 'A', 'relay': 'wss://r', 'key': 'a' * 43, 'primary': true},
        {'id': 'b', 'name': 'B', 'relay': 'wss://r', 'key': 'b' * 43, 'primary': true},
      ],
    });
    final dupParsed = PhoneHostStore.parse(dupRaw);
    expect(dupParsed[0].primary, isTrue);
    expect(dupParsed[1].primary, isFalse);

    // Top-level primaryId is also respected on parse.
    final topRaw = jsonEncode({
      'version': 2,
      'primaryId': 'b',
      'hosts': [
        {'id': 'a', 'name': 'A', 'relay': 'wss://r', 'key': 'a' * 43},
        {'id': 'b', 'name': 'B', 'relay': 'wss://r', 'key': 'b' * 43},
      ],
    });
    final topParsed = PhoneHostStore.parse(topRaw);
    expect(topParsed[0].primary, isFalse);
    expect(topParsed[1].primary, isTrue);
    expect(PhoneHostStore.primaryHostId(topParsed), 'b');
  });
}
