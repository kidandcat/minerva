import '../mcp/display_mcp_server.dart';
import '../tools/tool_provider.dart';
import 'signing.dart';
import 'webhooks.dart';

/// The webhooks' brain tools: webhook_list, and webhook, whose actions create one (a fresh secret
/// URL for one sender), change what one is for or how its sender signs, give one a new URL, pause
/// them all, and delete (revoke) one. The registry stays on this Mac (see [Webhooks]).
class WebhookTools extends ToolProvider {
  WebhookTools(this.webhooks);

  final Webhooks webhooks;

  @override
  final List<McpTool> tools = const [tool, _listTool];

  static const tool = McpTool(
    'webhook',
    'Webhooks, one per sender (service, device, automation). action create: a fresh secret URL only '
        'that sender uses (never hand out another\'s); returns it (any path after it works); requests '
        'reach you as "[webhook <name>] …". update: its description (pass the whole new text) and/or '
        'signing; the URL stays. rotate: a new URL (e.g. leaked), the old one stops at once; the user '
        'sets it in the sender. pause: hold all requests for minutes (a flood, or quiet wanted), kept '
        'in the inbox, one line when it ends; 0 resumes. delete: revoke one, its URL stops at once.',
    {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['create', 'update', 'rotate', 'pause', 'delete'],
        },
        'name': {'type': 'string', 'description': 'Slug, e.g. github.'},
        'description': {'type': 'string', 'description': 'Who sends and how to handle it; shown with each request.'},
        'signing_scheme': {
          'type': 'string',
          'enum': ['svix', 'hmac-sha256', 'none'],
          'description': 'How the sender signs: svix (Resend, Clerk, Standard Webhooks), hmac-sha256 (GitHub '
              'and most: body HMAC in a header) or none. Then unsigned, stale or replayed requests are dropped.',
        },
        'signing_secret': {
          'type': 'string',
          'description': 'Vault field with the secret, as name.field (never the value).',
        },
        'signing_header': {'type': 'string', 'description': 'hmac-sha256: default X-Hub-Signature-256.'},
        'minutes': {'type': 'integer', 'description': 'pause: up to 1440.'},
      },
      'required': ['action'],
    },
  );

  static const _listTool = McpTool(
      'webhook_list',
      'Webhooks: name, description, date, signing and URL (key hidden: shown in full only on create or '
          'rotate).',
      {
    'type': 'object',
    'properties': {},
  });

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name == _listTool.name) return ToolResult(describe(webhooks));
    if (name != tool.name) return ToolResult.error('error: unknown tool $name');
    final n = '${args['name'] ?? ''}';
    try {
      switch (args['action']) {
        case 'create':
          final signing = _signing(args);
          if (signing case (_, final String error)) return ToolResult.error('error: $error');
          final h = await webhooks.create(n, description: '${args['description'] ?? ''}', signing: signing?.$1);
          return ToolResult(
            'created webhook ${h.name}: ${webhooks.urlOf(h)}\n'
            'Status: ${webhooks.status}. Requests to it arrive as "[webhook ${h.name}] …".',
          );
        case 'update':
          final signing = _signing(args);
          if (signing case (_, final String error)) return ToolResult.error('error: $error');
          final description = args['description'];
          final h = await webhooks.update(n,
              description: description is String ? description : null,
              signing: signing?.$1,
              unsigned: signing != null && signing.$1 == null);
          return h == null
              ? ToolResult.error('error: no webhook "$n"')
              : ToolResult('updated webhook ${h.name}; its URL is unchanged. Signing: ${_signingText(webhooks, h)}');
        case 'rotate':
          final h = await webhooks.rotate(n);
          return h == null
              ? ToolResult.error('error: no webhook "$n"')
              : ToolResult('webhook ${h.name} has a new URL (the old one no longer works): ${webhooks.urlOf(h)}');
        case 'pause':
          final minutes = ((args['minutes'] as num?)?.toInt() ?? 0).clamp(0, 1440);
          webhooks.pause(Duration(minutes: minutes));
          return ToolResult(minutes == 0
              ? 'webhooks resumed'
              : 'webhooks paused for $minutes min: their requests wait in the inbox; you get one line when it ends');
        case 'delete':
          return await webhooks.delete(n)
              ? ToolResult('deleted webhook ${Webhooks.normalizeName(n)}: its URL no longer works')
              : ToolResult.error('error: no webhook "$n"');
      }
    } on WebhookException catch (e) {
      return ToolResult.error('error: $e');
    }
    return const ToolResult.error('error: action must be create, update, rotate, pause or delete');
  }

  /// The signing the tool call asks for: null (unchanged), (null, null) for none, or an error.
  static (WebhookSigning?, String?)? _signing(Map<String, dynamic> args) {
    final scheme = args['signing_scheme'];
    if (scheme == null || scheme == '') return null;
    if (scheme == 'none') return (null, null);
    final s = WebhookSigning.fromJson({'scheme': scheme, 'secret': args['signing_secret'], 'header': args['signing_header']});
    if (s == null) return (null, 'signing needs signing_scheme svix or hmac-sha256 and signing_secret as name.field');
    return (s, null);
  }

  static String _signingText(Webhooks webhooks, Webhook h) {
    final s = webhooks.signingOf(h);
    if (s == null) return 'none (the URL\'s key is the only check)';
    final missing = webhooks.secretOf?.call(s.secret) == null ? ' — MISSING in the vault: its requests are dropped' : '';
    return '$s$missing';
  }

  /// The webhooks for the brain, one per line.
  static String describe(Webhooks webhooks) {
    final items = webhooks.hooks;
    final status = 'Status: ${webhooks.status}.';
    if (items.isEmpty) return 'no webhooks\n$status';
    return [
      for (final h in items)
        '${h.name}${h.description.isEmpty ? '' : ' — ${h.description}'}'
            '${h.created == null ? '' : ' (created ${h.created!.toLocal().toIso8601String().substring(0, 10)})'}: '
            '${webhooks.maskedUrlOf(h) ?? 'URL unknown until webhooks start'}; signing: ${_signingText(webhooks, h)}',
      if (webhooks.pausedUntil case final until? when until.isAfter(DateTime.now()))
        'Paused until ${until.toIso8601String().substring(11, 16)}.',
      status,
    ].join('\n');
  }
}
