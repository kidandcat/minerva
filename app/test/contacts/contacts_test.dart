import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/untrusted.dart';
import 'package:minerva/contacts/contact_tools.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/mcp/tool_catalog.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/voice/voice_levels.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  group('Store contacts CRUD and search', () {
    late Directory tmp;
    late Store store;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-contacts-store');
      store = Store.memory(tmp.path);
    });

    tearDown(() {
      store.close();
      tmp.deleteSync(recursive: true);
    });

    test('add, get, list sorting/limit, update partial/clear, delete and normalization', () {
      final id1 = store.addContact(
        name: '  María López  ',
        description: '  Dentista en Madrid  ',
        emails: ['  Maria@Example.com ', 'maria@example.com', '  ', 'clinica@example.com'],
        phones: [' +34 600-11-22-33 ', '+34600112233', '', '(91) 555 00 11'],
        address: '  Calle Mayor 10, Madrid  ',
        language: '  ES  ',
        createdAt: 1000,
      );
      final id2 = store.addContact(name: 'Ana García', createdAt: 2000);
      final id3 = store.addContact(name: 'Carlos', language: 'EN', createdAt: 3000);

      expect(() => store.addContact(name: '   '), throwsArgumentError);

      final c1 = store.contactById(id1)!;
      expect(c1.name, 'María López');
      expect(c1.description, 'Dentista en Madrid');
      expect(c1.emails, ['Maria@Example.com', 'clinica@example.com']);
      expect(c1.phones, ['+34 600-11-22-33', '(91) 555 00 11']);
      expect(c1.address, 'Calle Mayor 10, Madrid');
      expect(c1.language, 'es');
      expect(c1.createdAt, DateTime.fromMillisecondsSinceEpoch(1000));
      expect(c1.updatedAt, DateTime.fromMillisecondsSinceEpoch(1000));

      final listed = store.listContacts();
      expect([for (final c in listed) c.name], ['Ana García', 'Carlos', 'María López']);
      expect([for (final c in store.listContacts(limit: 2)) c.name], ['Ana García', 'Carlos']);

      expect(store.updateContact(9999, name: 'Ghost'), isFalse);
      expect(() => store.updateContact(id1, name: '  '), throwsArgumentError);

      // Partial update preserves untouched fields.
      expect(
        store.updateContact(id1, language: 'RU', updatedAt: 5000),
        isTrue,
      );
      final updated1 = store.contactById(id1)!;
      expect(updated1.language, 'ru');
      expect(updated1.description, 'Dentista en Madrid');
      expect(updated1.emails, ['Maria@Example.com', 'clinica@example.com']);
      expect(updated1.updatedAt, DateTime.fromMillisecondsSinceEpoch(5000));

      // Empty string and empty list clear fields.
      expect(
        store.updateContact(
          id1,
          description: '',
          emails: const [],
          phones: const [],
          address: '',
          language: '',
        ),
        isTrue,
      );
      final cleared = store.contactById(id1)!;
      expect(cleared.description, isEmpty);
      expect(cleared.emails, isEmpty);
      expect(cleared.phones, isEmpty);
      expect(cleared.address, isEmpty);
      expect(cleared.language, isEmpty);

      expect(store.deleteContact(id2), isTrue);
      expect(store.deleteContact(id2), isFalse);
      expect(store.contactById(id2), isNull);
      expect([for (final c in store.listContacts()) c.id], [id3, id1]);
    });

    test('partial search matches name, description, email, phone and address with diacritic folding and ranking', () {
      store.addContact(
        name: 'Elena Ruiz',
        description: 'Asistente de diseño en Barcelona',
        emails: ['elena.ruiz@studio.es'],
        phones: ['+34 612 34 56 78'],
        address: 'Avinguda Diagonal 200',
        language: 'es',
      );
      store.addContact(
        name: 'Álvaro Pérez',
        description: 'Amiga de Elena',
        emails: ['alvaro@mail.com'],
        phones: ['+34 (699) 88-77-66'],
        address: 'Calle Núñez de Balboa 15',
        language: 'es',
      );
      store.addContact(
        name: 'Kenji Sato',
        description: 'Proveedor Tokio',
        emails: ['kenji@tokyo.jp'],
        phones: ['+81 3-1234-5678'],
        address: 'Shibuya 1-2-3',
        language: 'ja',
      );

      // Diacritic-insensitive and ranked: name match ("Elena Ruiz") before description match ("Álvaro Pérez").
      expect(
        [for (final c in store.searchContacts('elena')) c.name],
        ['Elena Ruiz', 'Álvaro Pérez'],
      );
      expect([for (final c in store.searchContacts('alvaro')) c.name], ['Álvaro Pérez']);
      expect([for (final c in store.searchContacts('diseno')) c.name], ['Elena Ruiz']);
      expect([for (final c in store.searchContacts('nunez')) c.name], ['Álvaro Pérez']);

      // Email partial match.
      expect([for (final c in store.searchContacts('tokyo.jp')) c.name], ['Kenji Sato']);

      // Phone match ignoring separators, +, and mid-number substrings.
      expect([for (final c in store.searchContacts('6123456')) c.name], ['Elena Ruiz']);
      expect([for (final c in store.searchContacts('699-88')) c.name], ['Álvaro Pérez']);
      expect([for (final c in store.searchContacts('12345678')) c.name], ['Elena Ruiz', 'Kenji Sato']);

      // Multi-token cross-field query.
      expect([for (final c in store.searchContacts('elena barcelona')) c.name], ['Elena Ruiz']);
      expect(store.searchContacts('elena tokio'), isEmpty);

      // Empty query falls back to sorted list.
      expect(
        [for (final c in store.searchContacts('   ', limit: 2)) c.name],
        ['Elena Ruiz', 'Kenji Sato'],
      );
      expect(store.searchContacts('inexistente'), isEmpty);
    });

    test('migrates existing v15 database to v16 preserving project_views', () async {
      final dbDir = '${tmp.path}/v15';
      Directory(dbDir).createSync(recursive: true);
      final raw = sqlite3.open('$dbDir/minerva.db');
      raw.execute('''
        CREATE TABLE project_views (
          id INTEGER PRIMARY KEY,
          project TEXT NOT NULL COLLATE NOCASE,
          title TEXT NOT NULL,
          summary TEXT NOT NULL DEFAULT '',
          view_json TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          created_at INTEGER NOT NULL,
          dismissed_at INTEGER
        );
        INSERT INTO project_views(project, title, summary, view_json, status, created_at)
          VALUES ('minerva', 'Plan', 'Resumen', '{"title":"Plan","body":[]}', 'pending', 123);
        PRAGMA user_version = 15;
      ''');
      raw.close();

      final upgraded = await Store.open(dbDir);
      addTearDown(upgraded.close);

      expect(upgraded.db.select('PRAGMA user_version').first.values.first, 16);
      expect(upgraded.listProjectViews(project: 'minerva').single.title, 'Plan');
      final id = upgraded.addContact(name: 'Sofía', phones: ['+34 600000001']);
      expect(upgraded.contactById(id)?.name, 'Sofía');
    });
  });

  group('ContactTools MCP tool and security boundaries', () {
    late Directory tmp;
    late Store store;
    late bool onPhone;
    late List<Map<String, dynamic>> phoneCalls;
    late Map<String, dynamic>? Function() phoneReply;
    late ContactTools tools;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-contacts-tool');
      store = Store.memory(tmp.path);
      onPhone = false;
      phoneCalls = [];
      phoneReply = () => const {'text': 'ok', 'contacts': [], 'total': 0, 'truncated': false};
      tools = ContactTools(
        store: store,
        onPhone: () => onPhone,
        phone: (args) async {
          phoneCalls.add(args);
          return phoneReply();
        },
      );
    });

    tearDown(() {
      store.close();
      tmp.deleteSync(recursive: true);
    });

    test('tool is deferred in catalog, owner-only by default, withheld on webhooks, and states rules', () {
      expect(ToolCatalog.core, isNot(contains('contact')));
      expect(ToolCatalog.deferredNames, contains('contact'));
      final section = ToolCatalog.promptSection(tools.tools, DisplayMcpServer.loaderHint);
      expect(section, contains('- contact:'));

      expect(Untrusted.webhookTools, isNot(contains('contact')));
      expect(VoiceLevels.defaults[1], isNot(contains('contact')));
      expect(VoiceLevels.defaults[2], isNot(contains('contact')));

      final desc = ContactTools.tool.description;
      expect(desc, contains('phone_call'));
      expect(desc, contains('Before add, ask the user for any missing fields'));
      expect(desc, contains('description, emails, phones, address, language'));
      expect(desc, contains('leave blank if they say so'));

      final actionEnum =
          ((ContactTools.tool.inputSchema['properties'] as Map)['action'] as Map)['enum'] as List;
      expect(actionEnum, ['list', 'search', 'add', 'update', 'delete', 'phone_search']);
    });

    test('local actions list, search, add, update, delete and argument validation', () async {
      expect((await tools.call('contact', {'action': 'list'})).text, 'no contacts saved');
      expect((await tools.call('contact', {'action': 'bogus'})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'add'})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'add', 'name': 'Ana', 'emails': [123]})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'add', 'name': 'Ana', 'phones': 42})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'search'})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'update'})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'update', 'id': 1})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'delete'})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'delete', 'id': 99})).isError, isTrue);

      final added = await tools.call('contact', {
        'action': 'add',
        'name': 'Laura',
        'description': 'Hermana',
        'emails': ['laura@example.com'],
        'phones': '+34 600 111 222', // single string normalized to list
        'address': 'Calle Sol 5\nMadrid',
        'language': 'es',
      });
      expect(added.isError, isFalse);
      expect(added.text, contains('added contact 1:'));
      expect(added.text, contains('Calle Sol 5, Madrid'));

      final list = await tools.call('contact', {'action': 'list'});
      expect(list.text, contains('[1] Laura'));

      final found = await tools.call('contact', {'action': 'search', 'query': '600111'});
      expect(found.isError, isFalse);
      expect(found.text, contains('Laura'));

      expect((await tools.call('contact', {'action': 'search', 'query': 'nadie'})).text,
          'no contacts matching "nadie"');

      expect((await tools.call('contact', {'action': 'update', 'id': 1, 'name': '  '})).isError, isTrue);
      expect((await tools.call('contact', {'action': 'update', 'id': 99, 'name': 'Nope'})).isError, isTrue);

      final updated = await tools.call('contact', {
        'action': 'update',
        'id': 1,
        'language': 'en',
        'description': '',
      });
      expect(updated.isError, isFalse);
      expect(updated.text, contains('lang: en'));
      expect(updated.text, isNot(contains('Hermana')));

      final deleted = await tools.call('contact', {'action': 'delete', 'id': 1});
      expect(deleted.text, 'deleted contact 1');
      expect((await tools.call('contact', {'action': 'list'})).text, 'no contacts saved');
    });

    test('phone_search handles connected, truncated, empty, disconnected, permission, timeout and old APK',
        () async {
      // Disconnected.
      final offline = await tools.call('contact', {'action': 'phone_search', 'query': 'Ana'});
      expect(offline.isError, isTrue);
      expect(offline.text, contains('no Android phone is connected'));
      expect(phoneCalls, isEmpty);

      onPhone = true;
      // Formatted truncated results with newline flattening.
      phoneReply = () => {
            'text': 'ok',
            'contacts': [
              {
                'name': 'Ana\nGarcía',
                'phones': ['+34 611 222 333'],
                'emails': ['ana@example.com'],
                'addresses': ['Plaza\nMayor 1'],
              },
            ],
            'total': 4,
            'truncated': true,
          };
      final ok = await tools.call('contact', {'action': 'phone_search', 'query': 'ana', 'limit': 1});
      expect(ok.isError, isFalse);
      expect(phoneCalls.single, {'query': 'ana', 'limit': 1});
      expect(ok.text, contains('showing 1 of 4'));
      expect(ok.text, contains('- Ana, García | phones: +34 611 222 333 | emails: ana@example.com | address: Plaza, Mayor 1'));

      // Empty results.
      phoneReply = () => {'text': 'ok', 'contacts': [], 'total': 0, 'truncated': false};
      expect((await tools.call('contact', {'action': 'phone_search'})).text, 'no contacts found on the phone');
      expect((await tools.call('contact', {'action': 'phone_search', 'query': 'zzz'})).text,
          'no phone contacts matching "zzz"');

      // Fallback when contacts array is omitted.
      phoneReply = () => {'text': 'raw reply'};
      expect((await tools.call('contact', {'action': 'phone_search'})).text, 'raw reply');

      // Timeout (null).
      phoneReply = () => null;
      final timeout = await tools.call('contact', {'action': 'phone_search'});
      expect(timeout.isError, isTrue);
      expect(timeout.text, contains('did not answer'));

      // Permission denied.
      phoneReply = () => {'text': 'Contacts permission was denied on the phone.', 'error': true};
      final denied = await tools.call('contact', {'action': 'phone_search'});
      expect(denied.isError, isTrue);
      expect(denied.text, 'error: Contacts permission was denied on the phone.');

      // Older APK.
      phoneReply = () => {'text': 'error: unknown phone tool phone_contacts', 'error': true};
      final oldApk = await tools.call('contact', {'action': 'phone_search'});
      expect(oldApk.isError, isTrue);
      expect(oldApk.text, contains('too old'));
    });
  });

  group('RemoteAssistant phone_contacts RPC', () {
    test('returns contacts payload and does not trigger phone overlay hide hook', () async {
      final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43);
      addTearDown(a.dispose);

      final sent = <Map<String, Object?>>[];
      var phoneToolStartCalls = 0;
      a.onSendForTest = sent.add;
      a.onPhoneToolStart = () async {
        phoneToolStartCalls++;
      };
      a.searchPhoneContacts = ({String query = '', int limit = 25}) async {
        expect(query, 'juan');
        expect(limit, 10);
        return {
          'contacts': [
            {
              'name': 'Juan',
              'phones': ['+34 600 123 456'],
              'emails': const [],
              'addresses': const [],
            },
          ],
          'total': 3,
          'truncated': true,
        };
      };

      a.handleMessage({
        't': 'tool',
        'id': 42,
        'name': 'phone_contacts',
        'args': {'query': 'juan', 'limit': 10},
      });
      await Future<void>.delayed(Duration.zero);

      expect(phoneToolStartCalls, 0);
      expect(sent, hasLength(1));
      expect(sent.single['t'], 'result');
      expect(sent.single['id'], 42);
      expect(sent.single['text'], 'ok');
      expect(sent.single['total'], 3);
      expect(sent.single['truncated'], isTrue);
      expect((sent.single['contacts'] as List).single['name'], 'Juan');

      // Error propagation.
      a.searchPhoneContacts = ({String query = '', int limit = 25}) async =>
          throw 'Contacts permission is required on the phone.';
      final err = await a.phoneContactsResult({});
      expect(err, {
        'text': 'error: Contacts permission is required on the phone.',
        'error': true,
      });
    });
  });
}
