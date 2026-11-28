import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minerva/webhooks/resend.dart';
import 'package:minerva/webhooks/webhooks.dart';

/// A request as the helper hands it over, for Resend's real email.received body.
Map<String, dynamic> _received(String file, {String id = '0b6c1f2e-0000-4000-8000-000000000001'}) => {
      't': 'webhook',
      'webhook': 'resend',
      'description': 'Resend inbound email: report each one briefly.',
      'method': 'POST',
      'path': '/',
      'remote': '127.0.0.1',
      'headers': {
        'Svix-Id': ['msg_1'],
        'Content-Type': ['application/json'],
      },
      'body': jsonEncode({
        'created_at': '2026-11-28T17:54:33.000Z',
        'data': {
          'attachments': [],
          'cc': [],
          'email_id': id,
          'from': 'sophie@example.com',
          'subject': 'Arca has a page on Example',
          'to': ['hola@example.org'],
        },
        'type': 'email.received',
      }),
      'base64': false,
      'size': 369,
      'file': file,
    };

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('minerva-resend-test'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('only Resend email.received requests have an email id', () {
    expect(ResendInbound.receivedEmailId(_received('/x.json')), '0b6c1f2e-0000-4000-8000-000000000001');
    expect(ResendInbound.receivedEmailId({'body': '{"type":"email.delivered","data":{"email_id":"a"}}'}), isNull);
    expect(ResendInbound.receivedEmailId({'body': 'not json'}), isNull);
    expect(ResendInbound.receivedEmailId(_received('/x.json', id: '../../emails')), isNull);
  });

  test('fetches the full email, saves it next to the request and the brain gets it instead of the JSON', () async {
    final file = '${tmp.path}/20261128T175438.398-7.json';
    late http.Request asked;
    final resend = ResendInbound(
      apiKey: () => 're_test',
      client: () => MockClient((r) async {
        asked = r;
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'object': 'email',
            'id': '0b6c1f2e-0000-4000-8000-000000000001',
            'from': 'Sophie <sophie@example.com>',
            'to': ['hola@example.org'],
            'cc': [],
            'reply_to': ['sophie@example.com'],
            'received_for': ['hola@example.org'],
            'subject': 'Arca has a page on Example',
            'created_at': '2026-11-28T17:54:36.504Z',
            'text': null,
            'html': '<html><head><style>p{}</style></head><body><p>Hi there,</p><p>I&#39;ve given Arca a page: '
                '<a href="https://example.com/tool/arca">see it</a>&nbsp;&amp; vote.</p></body></html>',
            'authentication': {'spf': 'pass', 'dkim': 'pass', 'dmarc': 'pass'},
            'attachments': [
              {'id': 'a1', 'filename': 'factura.pdf', 'content_type': 'application/pdf', 'size': 1234},
            ],
          })),
          200,
        );
      }),
    );
    final ev = _received(file);
    await resend.enrich(ev);
    expect(asked.url.toString(), 'https://api.resend.com/emails/receiving/0b6c1f2e-0000-4000-8000-000000000001');
    expect(asked.headers['Authorization'], 'Bearer re_test');
    expect(ev['email_file'], '${tmp.path}/20261128T175438.398-7.email.json');
    expect(jsonDecode(File(ev['email_file'] as String).readAsStringSync())['subject'], 'Arca has a page on Example');

    final text = Webhooks.describe(ev);
    expect(text, startsWith('[webhook resend] a request from the internet (from 127.0.0.1)\nWebhook for: Resend inbound email'));
    expect(text, contains('│ From: Sophie <sophie@example.com>\n│ To: hola@example.org\n│ Reply-To: sophie@example.com\n'));
    expect(text, contains('│ Subject: Arca has a page on Example\n'));
    expect(text, contains('│ Authentication: spf pass, dkim pass, dmarc pass\n'));
    expect(text, contains('│ Attachments: factura.pdf (application/pdf, 1234 B)\n'));
    expect(text, contains("│ Text:\n│ Hi there,\n│ I've given Arca a page: see it (https://example.com/tool/arca) & vote.\n"));
    expect(text, contains('Full email (text, HTML, headers): ${ev['email_file']}'));
    expect(text, contains('{{' 'vault:resend.api_key}}'));
    expect(text, isNot(contains('Svix-Id')));
    expect(text, isNot(contains('"type":"email.received"')));
    expect(text, contains('Full request: $file'));
  });

  test('without a key or when Resend fails the brain gets the envelope and why', () async {
    final noKey = _received('/x.json');
    await ResendInbound(apiKey: () => null).enrich(noKey);
    expect(noKey['email'], isNull);
    final text = Webhooks.describe(noKey);
    expect(text, contains('could not be fetched: no Resend API key in the vault (credential "resend", field "api_key"'));
    expect(text, contains('"subject":"Arca has a page on Example"'));

    final failed = _received('/x.json');
    final denied = MockClient((_) async => http.Response('{"message":"restricted"}', 401));
    await ResendInbound(apiKey: () => 're_x', client: () => denied).enrich(failed);
    expect(failed['email_error'], 'Resend API answered 401: {"message":"restricted"}');
  });

  test('other requests are left alone', () async {
    var calls = 0;
    final ev = <String, dynamic>{'webhook': 'github', 'body': '{"action":"opened"}', 'file': '/x.json'};
    final client = MockClient((_) async {
      calls++;
      return http.Response('', 500);
    });
    await ResendInbound(apiKey: () => 're_x', client: () => client).enrich(ev);
    expect(calls, 0);
    expect(ev.keys, unorderedEquals(['webhook', 'body', 'file']));
  });

  test('HTML to text', () {
    expect(
      ResendInbound.htmlToText('<div>Hola<br>mundo</div><!-- x --><ul><li>uno</li><li>dos</li></ul>'
          '<script>alert(1)</script><a href="mailto:a@b.c">a@b.c</a> &euro;5 &#x41;'),
      'Hola\nmundo\n- uno\n- dos\na@b.c €5 A',
    );
  });

  test('requests are delivered in order, each after its enrichment', () async {
    final got = <String>[];
    final hooks = Webhooks(
      relay: 'wss://minerva.example',
      dir: tmp.path,
      onWebhook: (ev) => got.add('${ev['n']}:${ev['extra'] ?? '-'}'),
      enrich: (ev) async {
        if (ev['n'] == 1) await Future<void>.delayed(const Duration(milliseconds: 30));
        if (ev['n'] == 2) throw StateError('boom');
        ev['extra'] = 'x';
      },
    );
    for (final n in [1, 2, 3]) {
      hooks.receiveLine(jsonEncode({'t': 'webhook', 'webhook': 'resend', 'n': n}));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(got, ['1:x', '2:-', '3:x']);
  });

  test('a webhook\'s description can be changed, keeping its key', () async {
    File('${tmp.path}/hooks.json').writeAsStringSync(jsonEncode({
      'webhooks': [
        {'name': 'resend', 'description': 'old', 'key': 'abcdefghijklmnopqrstuvwx', 'created': '2026-11-24T23:19:51Z'},
      ],
    }));
    final hooks = Webhooks(relay: 'wss://minerva.example', dir: tmp.path, onWebhook: (_) {})..loadRegistry();
    expect((await hooks.update('Resend', description: ' new rules '))!.description, 'new rules');
    expect(await hooks.update('nope', description: 'x'), isNull);
    final saved = (jsonDecode(File('${tmp.path}/hooks.json').readAsStringSync())['webhooks'] as List).single as Map;
    expect(saved['description'], 'new rules');
    expect(saved['key'], 'abcdefghijklmnopqrstuvwx');
    expect(saved['created'], '2026-11-24T23:19:51.000Z');
  });
}
