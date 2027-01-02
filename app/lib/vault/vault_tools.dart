import 'dart:convert';
import 'dart:io';

import '../app/host_platform.dart';

import '../l10n/l10n.dart';
import '../mcp/display_mcp_server.dart';
import '../tools/command_tools.dart';
import '../tools/tool_provider.dart';
import 'vault.dart';

/// The vault's brain tools: list, save, delete and restore saved credentials (a deleted one
/// stays in the vault's trash for [Vault.trashDays] days). [requestTool] (ask the user for
/// one on the display) is run by the assistant, because it shows a form; [requestForm] builds it.
/// Workers ([worker]) get vault_list and vault_save only.
///
/// vault_save takes its value from a source the model need not read (the clipboard, a file) or
/// one it already has; files in [protect] (Minerva's own secrets) are refused as sources.
///
/// No tool ever returns a value.
class VaultTools extends ToolProvider {
  VaultTools(this.vault,
      {bool worker = false, String? home, this.protect = const [], Future<String> Function()? clipboard})
      : tools = [_listTool, _saveTool, if (!worker) ...[_deleteTool, _restoreTool]],
        home = home ?? HostPlatform.homeDir(),
        clipboard = clipboard ?? HostPlatform.readClipboard;

  final Vault vault;
  final String home;
  final List<String> protect;

  /// The clipboard's text (pbpaste on the Mac; tests give their own).
  final Future<String> Function() clipboard;

  /// A file read by vault_save is a credential, not a document.
  static const maxFileBytes = 64 * 1024;

  @override
  final List<McpTool> tools;

  static const _listTool = McpTool(
    'vault_list',
    'Saved credentials (logins, tokens, keys): names, descriptions and field names, never values. '
        'Write {{vault:name.field}} where a value goes in run_command, write_file or type_text; '
        'Minerva fills it in and scrubs it from results.',
    {'type': 'object', 'properties': {}},
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static const _saveTool = McpTool(
    'vault_save',
    'Save one credential field into the encrypted vault, from the clipboard (from_clipboard), a file '
        '(from_file, e.g. one a command wrote; trimmed) or a value you already have (value): exactly one. '
        'The value is never shown; use {{vault:name.field}} afterwards.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Slug, e.g. github.'},
        'field': {'type': 'string', 'description': 'e.g. username, password, token.'},
        'from_clipboard': {'type': 'boolean'},
        'from_file': {'type': 'string'},
        'value': {'type': 'string'},
        'description': {'type': 'string'},
        'secret': {'type': 'boolean', 'description': 'Hidden and scrubbed (default true).'},
        'overwrite': {'type': 'boolean', 'description': 'Replace a field that already has another value.'},
      },
      'required': ['name', 'field'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static const _deleteTool = McpTool(
    'vault_delete',
    'Delete a saved credential. It stays in the vault\'s trash for 30 days (vault_restore brings it '
        'back).',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static const _restoreTool = McpTool(
    'vault_restore',
    'Restore a credential deleted in the last 30 days (vault_list shows them).',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  static const requestTool = McpTool(
    'vault_request',
    'Ask the user for a credential with a form on the display; it goes into the encrypted vault, '
        'you never see the values. Returns at once; then "[display] saved credential <name>" or '
        '"... cancelled". An existing name gets the fields given updated.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Slug, e.g. github.'},
        'description': {'type': 'string', 'description': 'Shown to the user.'},
        'fields': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'name': {'type': 'string', 'description': 'e.g. username, password, token.'},
              'label': {'type': 'string'},
              'secret': {'type': 'boolean', 'description': 'Hidden and scrubbed.'},
            },
            'required': ['name'],
          },
        },
      },
      'required': ['name', 'description', 'fields'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

  /// The `form` display call for a [requestTool] call, or an error text.
  static Object requestForm(Map<String, dynamic> args) {
    final name = Vault.normalizeName('${args['name'] ?? ''}');
    if (!Vault.validName(name)) return 'error: name must be a slug like github (a-z, 0-9, - and _)';
    final description = '${args['description'] ?? ''}'.trim();
    final raw = args['fields'];
    if (raw is! List || raw.isEmpty) return 'error: fields are required';
    final fields = <Map<String, Object?>>[];
    for (final f in raw) {
      if (f is! Map) return 'error: each field is {name, label, secret}';
      final fname = '${f['name'] ?? ''}'.trim();
      if (!Vault.validFieldName(fname)) return 'error: invalid field name "$fname" (a-z, 0-9, - and _)';
      fields.add({
        'name': fname,
        'label': '${f['label'] ?? fname}',
        'type': f['secret'] == false ? 'text' : 'secret',
        'required': true,
      });
    }
    return <String, dynamic>{
      'title': strings.vaultFormTitle(name),
      'id': 'vault-$name',
      'intro': [if (description.isNotEmpty) description, strings.vaultFormNote].join('\n\n'),
      'submit': strings.vaultSave,
      'cancel': strings.cancel,
      'vault': name,
      'vaultDescription': description,
      'fields': fields,
    };
  }

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (vault.loadError != null) return ToolResult.error('error: ${vault.loadError}');
    switch (name) {
      case 'vault_list':
        return ToolResult(describe(vault));
      case 'vault_save':
        return _save(args);
      case 'vault_delete':
        final n = '${args['name'] ?? ''}';
        try {
          return await vault.delete(n)
              ? ToolResult('deleted credential ${Vault.normalizeName(n)}')
              : ToolResult.error('error: no credential "$n"');
        } on VaultException catch (e) {
          return ToolResult.error('error: $e');
        }
      case 'vault_restore':
        final n = '${args['name'] ?? ''}';
        try {
          return await vault.restore(n)
              ? ToolResult('restored credential ${Vault.normalizeName(n)}')
              : ToolResult.error('error: "$n" is not in the trash');
        } on VaultException catch (e) {
          return ToolResult.error('error: $e');
        }
    }
    return ToolResult.error('error: unknown tool $name');
  }

  /// vault_save. No text it returns (errors included) holds the value.
  Future<ToolResult> _save(Map<String, dynamic> args) async {
    final name = Vault.normalizeName('${args['name'] ?? ''}');
    if (!Vault.validName(name)) return const ToolResult.error('error: name must be a slug like github (a-z, 0-9, - and _)');
    final field = '${args['field'] ?? ''}'.trim();
    if (!Vault.validFieldName(field)) return ToolResult.error('error: invalid field name "$field" (a-z, 0-9, - and _)');
    final fromClipboard = args['from_clipboard'] == true;
    final file = args['from_file'];
    final fromFile = file is String && file.trim().isNotEmpty ? file.trim() : null;
    final literal = args['value'] is String ? args['value'] as String : null;
    if ([fromClipboard, fromFile != null, literal != null].where((s) => s).length != 1) {
      return const ToolResult.error('error: give exactly one source: from_clipboard, from_file or value');
    }

    final String raw;
    final String source;
    if (fromClipboard) {
      try {
        raw = await clipboard();
      } catch (_) {
        return const ToolResult.error('error: the clipboard could not be read');
      }
      source = 'the clipboard';
    } else if (fromFile != null) {
      final path = _path(fromFile);
      final refused = CommandTools.guard(path, protect);
      if (refused != null) return ToolResult.error(refused);
      final f = File(path);
      if (!f.existsSync()) return ToolResult.error('error: no file $path');
      if (f.lengthSync() > maxFileBytes) {
        return ToolResult.error('error: $path is over ${maxFileBytes ~/ 1024} KB; a credential is smaller');
      }
      try {
        raw = utf8.decode(await f.readAsBytes());
      } on FormatException {
        return ToolResult.error('error: $path is not UTF-8 text');
      } on FileSystemException catch (e) {
        return ToolResult.error('error: $path could not be read (${e.osError?.message ?? e.message})');
      }
      source = path;
    } else {
      raw = literal!;
      source = 'the value given';
    }
    final value = raw.trim();
    if (value.isEmpty) return ToolResult.error('error: nothing to save: $source is empty');

    final ph = '{{vault:$name.$field}}';
    final old = vault[name]?.fields.where((f) => f.name == field).firstOrNull;
    if (old != null && old.value != value && args['overwrite'] != true) {
      return ToolResult.error('error: $ph already has another value; pass overwrite true to replace it');
    }
    final secret = args['secret'] is bool ? args['secret'] as bool : (old?.secret ?? true);
    try {
      await vault.save(name, '${args['description'] ?? ''}', [VaultField(field, value, secret: secret)]);
    } on VaultException catch (e) {
      return ToolResult.error('error: $e');
    }
    return ToolResult('saved $ph${secret ? '' : ' (not secret)'} from $source. You never see the value: write '
        '$ph where it goes.');
  }

  String _path(String p) => HostPlatform.resolvePath(p, home: home);

  /// The credentials for the brain: names, descriptions and field names only.
  static String describe(Vault vault) {
    final items = vault.credentials;
    final trash = vault.trash;
    return [
      if (items.isEmpty) 'no saved credentials',
      for (final c in items)
        '${c.name}${c.description.isEmpty ? '' : ' — ${c.description}'}: '
            '${c.fields.map((f) => '{{vault:${c.name}.${f.name}}}${f.secret ? '' : ' (not secret)'}').join(', ')}',
      if (trash.isNotEmpty)
        'deleted (vault_restore brings them back): '
            '${trash.map((t) => '${t.$1.name} until ${t.$2.toIso8601String().substring(0, 10)}').join(', ')}',
    ].join('\n');
  }
}
