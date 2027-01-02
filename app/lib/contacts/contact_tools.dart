import '../mcp/display_mcp_server.dart';
import '../store/store.dart';
import '../tools/tool_provider.dart';

/// Runs the `phone_contacts` RPC on the connected Android phone app; null when it did not answer.
typedef PhoneContactsCall = Future<Map<String, dynamic>?> Function(Map<String, dynamic> args);

/// Local people/contacts directory in Minerva's SQLite store, plus on-demand read-only lookup
/// against the connected Android phone's address book (`phone_search`).
class ContactTools extends ToolProvider {
  ContactTools({
    required this.store,
    required this.onPhone,
    required this.phone,
  });

  final Store store;

  /// Whether an Android phone remote is currently connected.
  final bool Function() onPhone;

  /// Sends a `phone_contacts` lookup to the connected phone.
  final PhoneContactsCall phone;

  /// Remote RPC tool name sent over `PhoneHost.call`.
  static const phoneRpcName = 'phone_contacts';

  static final _lineBreaksRe = RegExp(r'[\r\n]+');

  static const tool = McpTool(
    'contact',
    'Contacts directory (check before asking a number for phone_call). Actions: list(limit?), '
        'search(query,limit?: name/description/email/phone), '
        'add(name,description?,emails?,phones?,address?,language?), update(id,...), delete(id), '
        'phone_search(query?,limit?: search connected Android phone contacts). '
        'Before add, ask the user for any missing fields (description, emails, phones, address, '
        'language); leave blank if they say so.',
    {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['list', 'search', 'add', 'update', 'delete', 'phone_search'],
        },
        'id': {'type': 'integer'},
        'query': {'type': 'string'},
        'name': {'type': 'string'},
        'description': {'type': 'string'},
        'emails': {'type': 'array', 'items': {'type': 'string'}},
        'phones': {'type': 'array', 'items': {'type': 'string'}},
        'address': {'type': 'string'},
        'language': {'type': 'string'},
        'limit': {'type': 'integer'},
      },
      'required': ['action'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    ),
  );

  @override
  List<McpTool> get tools => const [tool];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name != tool.name) return ToolResult.error('error: unknown tool $name');
    final action = (args['action'] as String? ?? '').trim();
    switch (action) {
      case 'list':
        return _list(args);
      case 'search':
        return _search(args);
      case 'add':
        return _add(args);
      case 'update':
        return _update(args);
      case 'delete':
        return _delete(args);
      case 'phone_search':
        return _phoneSearch(args);
      default:
        return ToolResult.error(
          'error: unknown action "$action" (expected list, search, add, update, delete, phone_search)',
        );
    }
  }

  ToolResult _list(Map<String, dynamic> args) {
    final limit = ((args['limit'] as num?)?.toInt() ?? 50).clamp(1, 200);
    final items = store.listContacts(limit: limit);
    if (items.isEmpty) return const ToolResult('no contacts saved');
    return ToolResult(items.map(formatContact).join('\n'));
  }

  ToolResult _search(Map<String, dynamic> args) {
    final queryRes = _optionalString(args, 'query');
    if (queryRes.error != null) return ToolResult.error(queryRes.error!);
    final query = (queryRes.value ?? '').trim();
    if (query.isEmpty) return const ToolResult.error('error: query is required');
    final limit = ((args['limit'] as num?)?.toInt() ?? 20).clamp(1, 100);
    final items = store.searchContacts(query, limit: limit);
    if (items.isEmpty) return ToolResult('no contacts matching "$query"');
    return ToolResult(items.map(formatContact).join('\n'));
  }

  ToolResult _add(Map<String, dynamic> args) {
    final nameRes = _optionalString(args, 'name');
    if (nameRes.error != null) return ToolResult.error(nameRes.error!);
    final name = (nameRes.value ?? '').trim();
    if (name.isEmpty) return const ToolResult.error('error: name is required');

    final descRes = _optionalString(args, 'description');
    if (descRes.error != null) return ToolResult.error(descRes.error!);
    final addrRes = _optionalString(args, 'address');
    if (addrRes.error != null) return ToolResult.error(addrRes.error!);
    final langRes = _optionalString(args, 'language');
    if (langRes.error != null) return ToolResult.error(langRes.error!);
    final emailsRes = _optionalStringList(args, 'emails');
    if (emailsRes.error != null) return ToolResult.error(emailsRes.error!);
    final phonesRes = _optionalStringList(args, 'phones');
    if (phonesRes.error != null) return ToolResult.error(phonesRes.error!);

    final id = store.addContact(
      name: name,
      description: descRes.value ?? '',
      emails: emailsRes.value ?? const [],
      phones: phonesRes.value ?? const [],
      address: addrRes.value ?? '',
      language: langRes.value ?? '',
    );
    final created = store.contactById(id)!;
    return ToolResult('added contact $id:\n${formatContact(created)}');
  }

  ToolResult _update(Map<String, dynamic> args) {
    final id = (args['id'] as num?)?.toInt();
    if (id == null) return const ToolResult.error('error: id is required');

    final hasName = args['name'] != null;
    final hasDesc = args['description'] != null;
    final hasEmails = args['emails'] != null;
    final hasPhones = args['phones'] != null;
    final hasAddress = args['address'] != null;
    final hasLang = args['language'] != null;
    if (!hasName && !hasDesc && !hasEmails && !hasPhones && !hasAddress && !hasLang) {
      return const ToolResult.error(
        'error: provide at least one field to update (name, description, emails, phones, address, language)',
      );
    }

    final nameRes = _optionalString(args, 'name');
    if (nameRes.error != null) return ToolResult.error(nameRes.error!);
    if (hasName && nameRes.value!.trim().isEmpty) {
      return const ToolResult.error('error: name cannot be empty');
    }
    final descRes = _optionalString(args, 'description');
    if (descRes.error != null) return ToolResult.error(descRes.error!);
    final addrRes = _optionalString(args, 'address');
    if (addrRes.error != null) return ToolResult.error(addrRes.error!);
    final langRes = _optionalString(args, 'language');
    if (langRes.error != null) return ToolResult.error(langRes.error!);
    final emailsRes = _optionalStringList(args, 'emails');
    if (emailsRes.error != null) return ToolResult.error(emailsRes.error!);
    final phonesRes = _optionalStringList(args, 'phones');
    if (phonesRes.error != null) return ToolResult.error(phonesRes.error!);

    final ok = store.updateContact(
      id,
      name: hasName ? nameRes.value : null,
      description: hasDesc ? descRes.value : null,
      emails: hasEmails ? emailsRes.value : null,
      phones: hasPhones ? phonesRes.value : null,
      address: hasAddress ? addrRes.value : null,
      language: hasLang ? langRes.value : null,
    );
    if (!ok) return ToolResult.error('error: no contact $id');
    final updated = store.contactById(id)!;
    return ToolResult('updated contact $id:\n${formatContact(updated)}');
  }

  ToolResult _delete(Map<String, dynamic> args) {
    final id = (args['id'] as num?)?.toInt();
    if (id == null) return const ToolResult.error('error: id is required');
    if (!store.deleteContact(id)) return ToolResult.error('error: no contact $id');
    return ToolResult('deleted contact $id');
  }

  Future<ToolResult> _phoneSearch(Map<String, dynamic> args) async {
    final queryRes = _optionalString(args, 'query');
    if (queryRes.error != null) return ToolResult.error(queryRes.error!);
    final query = (queryRes.value ?? '').trim();
    final limit = ((args['limit'] as num?)?.toInt() ?? 25).clamp(1, 100);
    if (!onPhone()) {
      return const ToolResult.error(
        'error: no Android phone is connected right now; open the Minerva app on your phone and try again',
      );
    }
    final m = await phone({'query': query, 'limit': limit});
    if (m == null) {
      return const ToolResult.error(
        'error: the phone did not answer in time (it may have disconnected or be waiting for the Contacts permission dialog)',
      );
    }
    if (m['error'] == true) {
      final text = '${m['text'] ?? ''}'.trim();
      if (text.contains('unknown phone tool') || text.contains('unknown display tool')) {
        return const ToolResult.error(
          'error: the phone app is too old to read phone contacts; install the updated Android APK',
        );
      }
      return ToolResult.error(text.startsWith('error:') ? text : 'error: $text');
    }
    final rawContacts = m['contacts'];
    if (rawContacts is! List) {
      return ToolResult('${m['text'] ?? ''}');
    }
    if (rawContacts.isEmpty) {
      return ToolResult(
        query.isEmpty ? 'no contacts found on the phone' : 'no phone contacts matching "$query"',
      );
    }
    final total = (m['total'] as num?)?.toInt() ?? rawContacts.length;
    final truncated = m['truncated'] == true || total > rawContacts.length;
    final lines = <String>[
      if (truncated)
        'Phone contacts (showing ${rawContacts.length} of $total; refine query to narrow down):'
      else
        'Phone contacts ($total):',
    ];
    for (final raw in rawContacts) {
      if (raw is! Map) continue;
      final cName = _flat('${raw['name'] ?? ''}'.trim());
      final phones = _flatList(raw['phones']);
      final emails = _flatList(raw['emails']);
      final addresses = _flatList(raw['addresses']);
      final details = <String>[
        if (phones.isNotEmpty) 'phones: ${phones.join(', ')}',
        if (emails.isNotEmpty) 'emails: ${emails.join(', ')}',
        if (addresses.isNotEmpty) 'address: ${addresses.join(' / ')}',
      ];
      final title = cName.isEmpty ? '(unnamed)' : cName;
      lines.add(details.isEmpty ? '- $title' : '- $title | ${details.join(' | ')}');
    }
    return ToolResult(lines.join('\n'));
  }

  /// Formats a stored [Contact] as a single compact line for the brain.
  static String formatContact(Contact c) {
    final parts = <String>[
      if (c.description.isNotEmpty) _flat(c.description),
      if (c.phones.isNotEmpty) 'phones: ${c.phones.map(_flat).join(', ')}',
      if (c.emails.isNotEmpty) 'emails: ${c.emails.map(_flat).join(', ')}',
      if (c.address.isNotEmpty) 'address: ${_flat(c.address)}',
      if (c.language.isNotEmpty) 'lang: ${_flat(c.language)}',
    ];
    return parts.isEmpty ? '[${c.id}] ${c.name}' : '[${c.id}] ${c.name} | ${parts.join(' | ')}';
  }

  static String _flat(String s) => s.replaceAll(_lineBreaksRe, ', ').trim();

  static List<String> _flatList(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item != null && _flat('$item').isNotEmpty) _flat('$item'),
    ];
  }

  static ({String? value, String? error}) _optionalString(Map<String, dynamic> args, String key) {
    if (!args.containsKey(key) || args[key] == null) return (value: null, error: null);
    final v = args[key];
    if (v is! String) return (value: null, error: 'error: $key must be a string');
    return (value: v, error: null);
  }

  static ({List<String>? value, String? error}) _optionalStringList(
    Map<String, dynamic> args,
    String key,
  ) {
    if (!args.containsKey(key) || args[key] == null) return (value: null, error: null);
    final v = args[key];
    if (v is String) {
      final t = v.trim();
      return (value: t.isEmpty ? const [] : [t], error: null);
    }
    if (v is List) {
      final out = <String>[];
      for (final item in v) {
        if (item is! String) return (value: null, error: 'error: $key must be an array of strings');
        out.add(item);
      }
      return (value: out, error: null);
    }
    return (value: null, error: 'error: $key must be an array of strings');
  }
}
