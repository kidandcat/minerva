import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../app/host_platform.dart';

/// Resend inbound email. Resend's `email.received` webhook only carries the envelope (from, to,
/// cc, subject, ids, attachment metadata), never the body, so before the brain hears about one
/// [enrich] fetches the full message from Resend's API (`GET /emails/receiving/{id}`) with the API
/// key saved in the vault (credential `resend`, field `api_key`; it needs full access, a sending
/// key cannot read received mail). The answer is saved next to the request in the inbox
/// (`<request>.email.json`) and its fields go into the event as `email`, which [Webhooks.describe]
/// turns into the message. Any other request is left as it is.
class ResendInbound {
  ResendInbound({required this.apiKey, http.Client Function()? client, this.api = 'https://api.resend.com'})
      : _newClient = client ?? http.Client.new;

  /// The API key, read at each email so one saved while the app runs is used at once.
  final String? Function() apiKey;
  final String api;
  final http.Client Function() _newClient;

  /// Where the key goes in the vault, for the brain and the user.
  static const vaultName = 'resend';
  static const vaultField = 'api_key';

  /// The received email's id when [ev] is a Resend `email.received` request, else null.
  static String? receivedEmailId(Map<String, dynamic> ev) {
    if (ev['base64'] == true) return null;
    final Object? body;
    try {
      body = jsonDecode('${ev['body'] ?? ''}');
    } catch (_) {
      return null;
    }
    if (body is! Map || body['type'] != 'email.received') return null;
    final data = body['data'];
    final id = data is Map ? data['email_id'] : null;
    return id is String && RegExp(r'^[A-Za-z0-9-]{1,100}$').hasMatch(id) ? id : null;
  }

  /// Adds the full email to [ev] (`email`, `email_file`), or `email_error` saying why not.
  Future<void> enrich(Map<String, dynamic> ev) async {
    final id = receivedEmailId(ev);
    if (id == null) return;
    final key = apiKey()?.trim() ?? '';
    if (key.isEmpty) {
      ev['email_error'] = 'no Resend API key in the vault (credential "$vaultName", field "$vaultField", '
          'a full access key from resend.com/api-keys)';
      return;
    }
    final client = _newClient();
    try {
      final r = await client
          .get(Uri.parse('$api/emails/receiving/$id'), headers: {'Authorization': 'Bearer $key'})
          .timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) {
        ev['email_error'] = 'Resend API answered ${r.statusCode}: ${_clip(r.body, 300)}';
        return;
      }
      final email = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
      ev['email'] = summary(email);
      final file = ev['file'];
      if (file is String && file.endsWith('.json')) {
        final path = '${file.substring(0, file.length - 5)}.email.json';
        try {
          // The inbox is the helper's (mode 0700, its files 0600); this one is pruned with it.
          final f = File(path);
          await f.create();
          await HostPlatform.restrictFile(path);
          await f.writeAsString(const JsonEncoder.withIndent('  ').convert(email));
          ev['email_file'] = path;
        } catch (e) {
          debugPrint('resend: could not save $path: $e');
        }
      }
    } catch (e) {
      ev['email_error'] = 'could not fetch it from Resend: $e';
    } finally {
      client.close();
    }
  }

  /// What the brain needs of Resend's received email: the people, subject, authentication,
  /// attachments and the text (the plain part, else the HTML part as text).
  static Map<String, dynamic> summary(Map<String, dynamic> e) {
    List<String> list(Object? v) => v is List ? [for (final x in v) '$x'] : (v == null || v == '' ? [] : ['$v']);
    final text = '${e['text'] ?? ''}'.trim();
    return {
      'id': e['id'],
      'from': '${e['from'] ?? ''}',
      'to': list(e['to']),
      'cc': list(e['cc']),
      'reply_to': list(e['reply_to']),
      'received_for': list(e['received_for']),
      'subject': '${e['subject'] ?? ''}',
      'created_at': '${e['created_at'] ?? ''}',
      if (e['authentication'] is Map) 'authentication': e['authentication'],
      'attachments': [
        for (final a in e['attachments'] is List ? e['attachments'] as List : const [])
          if (a is Map)
            {
              'filename': '${a['filename'] ?? ''}',
              'content_type': '${a['content_type'] ?? ''}',
              'size': a['size'],
              if (a['content_disposition'] != null) 'disposition': '${a['content_disposition']}',
            },
      ],
      'text': text.isNotEmpty ? text : htmlToText('${e['html'] ?? ''}'),
    };
  }

  /// HTML to readable text: no head, styles or scripts, line breaks for blocks, links kept as
  /// "text (url)", entities decoded, blank lines squeezed.
  static String htmlToText(String html) {
    if (html.trim().isEmpty) return '';
    var s = html
        .replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '')
        .replaceAll(RegExp(r'<(head|style|script|title)\b.*?</\1\s*>', caseSensitive: false, dotAll: true), '')
        .replaceAllMapped(
          RegExp(r'''<a\b[^>]*?href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a\s*>''', caseSensitive: false, dotAll: true),
          (m) {
            final label = m[2]!.replaceAll(RegExp(r'<[^>]*>'), '').trim();
            final url = m[1]!.trim();
            if (url.startsWith('mailto:') || label == url || label.isEmpty) return label.isEmpty ? url : label;
            return '$label ($url)';
          },
        )
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</(p|div|tr|li|h[1-6]|table|blockquote)\s*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<li\b[^>]*>', caseSensitive: false), '- ')
        .replaceAll(RegExp(r'<[^>]*>'), '');
    s = s.replaceAllMapped(RegExp(r'&(#x?[0-9a-fA-F]+|[a-zA-Z]+);'), (m) {
      final n = m[1]!;
      if (n.startsWith('#')) {
        final hex = n[1] == 'x' || n[1] == 'X';
        final code = hex ? int.tryParse(n.substring(2), radix: 16) : int.tryParse(n.substring(1));
        return code == null || code > 0x10FFFF ? m[0]! : String.fromCharCode(code);
      }
      return _entities[n.toLowerCase()] ?? m[0]!;
    });
    return s
        .split('\n')
        .map((l) => l.replaceAll(RegExp(r'[ \t ]+'), ' ').trim())
        .join('\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  static const _entities = {
    'nbsp': ' ',
    'amp': '&',
    'lt': '<',
    'gt': '>',
    'quot': '"',
    'apos': "'",
    'zwnj': '',
    'zwj': '',
    'shy': '',
    'ndash': '–',
    'mdash': '—',
    'hellip': '…',
    'laquo': '«',
    'raquo': '»',
    'euro': '€',
    'copy': '©',
    'rsquo': '’',
    'lsquo': '‘',
    'rdquo': '”',
    'ldquo': '“',
  };

  /// The email for the brain's message, its text cut at [maxText].
  static String describe(Map<String, dynamic> email, {String? file, int maxText = 6000}) {
    final b = StringBuffer('Email received (full message fetched from Resend):\n');
    String join(Object? v) => v is List ? v.join(', ') : '${v ?? ''}';
    b.writeln('From: ${email['from']}');
    b.writeln('To: ${join(email['to'])}');
    for (final (label, field) in [('Cc', 'cc'), ('Reply-To', 'reply_to')]) {
      final v = join(email[field]);
      if (v.isNotEmpty) b.writeln('$label: $v');
    }
    final forList = join(email['received_for']);
    if (forList.isNotEmpty && forList != join(email['to'])) b.writeln('Received for: $forList');
    b.writeln('Subject: ${email['subject']}');
    if ('${email['created_at'] ?? ''}'.isNotEmpty) b.writeln('Received: ${email['created_at']}');
    final auth = email['authentication'];
    if (auth is Map && auth.isNotEmpty) {
      b.writeln('Authentication: ${[for (final e in auth.entries) '${e.key} ${e.value}'].join(', ')}');
    }
    final atts = email['attachments'];
    if (atts is List && atts.isNotEmpty) {
      b.writeln('Attachments: ${[
        for (final a in atts) '${a['filename']} (${a['content_type']}${a['size'] == null ? '' : ', ${a['size']} B'})',
      ].join('; ')}');
    }
    final text = '${email['text'] ?? ''}';
    b.writeln(text.isEmpty ? 'Text: (empty)' : 'Text:\n${_clip(text, maxText)}');
    if (file != null) b.writeln('Full email (text, HTML, headers): $file');
    if (atts is List && atts.isNotEmpty) {
      b.writeln('To download attachments: GET https://api.resend.com/emails/receiving/${email['id']}/attachments '
          'with "Authorization: Bearer {{vault:$vaultName.$vaultField}}" (each has a download_url).');
    }
    return b.toString();
  }

  static String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}… [cut, ${s.length} chars]';
}
