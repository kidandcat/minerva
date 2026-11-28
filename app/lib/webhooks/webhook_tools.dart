import '../mcp/display_mcp_server.dart';
import '../tools/tool_provider.dart';
import 'signing.dart';
import 'webhooks.dart';

/// The webhooks' brain tools: create one (a fresh secret URL for one sender), list them, change
/// what one is for or how its sender signs, give one a new URL, pause them all, and delete
/// (revoke) them. The registry stays on this Mac (see [Webhooks]).
class WebhookTools extends ToolProvider {
  WebhookTools(this.webhooks);

  final Webhooks webhooks;

  @override
  final List<McpTool> tools = const [_createTool, _listTool, _updateTool, _rotateTool, _pauseTool, _deleteTool];

  static const _signingProps = {
    'signing_scheme': {
      'type': 'string',
      'enum': ['svix', 'hmac-sha256', 'none'],
      'description': 'How the sender signs its requests, if it does: svix (Resend, Clerk, any Standard '
          'Webhooks sender), hmac-sha256 (GitHub and most others: HMAC of the body in a header) or none. '
          'With one set, requests without a valid, fresh, unrepeated signature are dropped.',
    },
    'signing_secret': {
      'type': 'string',
      'description': 'The vault field holding the signing secret, as name.field (never the value). Ask '
          'the user to save it in the vault first.',
    },
    'signing_header': {'type': 'string', 'description': 'hmac-sha256 only: the header, default X-Hub-Signature-256.'},
  };

  static const _createTool = McpTool(
    'webhook_create',
    'Create a new webhook for one sender (a service, a device, an automation): a fresh secret URL '
        'that only it uses. Use it whenever the user wants to add or connect a webhook; never hand '
        'out another webhook\'s URL. Returns the URL to set in the sender (any path after it works). '
        'Requests to it reach you as "[webhook <name>] …"; others are rejected before they reach you.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Slug for the sender, e.g. github or stripe-shop.'},
        'description': {
          'type': 'string',
          'description': 'Who sends to it and what to do with its requests; shown with each one.',
        },
        ..._signingProps,
      },
      'required': ['name'],
    },
  );

  static const _listTool = McpTool(
      'webhook_list',
      'Registered webhooks: name, description, created date, signing and URL (its key hidden: the full URL '
          'is only shown when it is created or rotated).',
      {
    'type': 'object',
    'properties': {},
  });

  static const _updateTool = McpTool(
    'webhook_update',
    'Change what a webhook is for: its description (who sends to it and how to handle its requests, '
        'shown with each one), and/or how its sender signs requests. Its URL stays the same. Use it when '
        'the user changes how a webhook\'s requests should be handled; pass the whole new text.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
        'description': {'type': 'string', 'description': 'The new description, replacing the old one.'},
        ..._signingProps,
      },
      'required': ['name'],
    },
  );

  static const _rotateTool = McpTool(
    'webhook_rotate',
    'Give a webhook a new secret URL: the old one stops working at once. Use it when its URL may have '
        'leaked; the user must then set the new URL in the sender.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
  );

  static const _pauseTool = McpTool(
    'webhook_pause',
    'Stop handing webhook requests to you for a while (a flood, or the user wants quiet): they are kept '
        'in the inbox and you get one line about them when the pause ends. minutes 0 resumes now.',
    {
      'type': 'object',
      'properties': {
        'minutes': {'type': 'integer', 'description': 'How long, up to 1440 (a day).'},
      },
      'required': ['minutes'],
    },
  );

  static const _deleteTool = McpTool(
    'webhook_delete',
    'Delete (revoke) a webhook: its URL stops working at once and its requests are rejected.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
  );

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    final n = '${args['name'] ?? ''}';
    try {
      switch (name) {
        case 'webhook_create':
          final signing = _signing(args);
          if (signing case (_, final String error)) return ToolResult.error('error: $error');
          final h = await webhooks.create(n, description: '${args['description'] ?? ''}', signing: signing?.$1);
          return ToolResult(
            'created webhook ${h.name}: ${webhooks.urlOf(h)}\n'
            'Status: ${webhooks.status}. Requests to it arrive as "[webhook ${h.name}] …".',
          );
        case 'webhook_list':
          return ToolResult(describe(webhooks));
        case 'webhook_update':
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
        case 'webhook_rotate':
          final h = await webhooks.rotate(n);
          return h == null
              ? ToolResult.error('error: no webhook "$n"')
              : ToolResult('webhook ${h.name} has a new URL (the old one no longer works): ${webhooks.urlOf(h)}');
        case 'webhook_pause':
          final minutes = ((args['minutes'] as num?)?.toInt() ?? 0).clamp(0, 1440);
          webhooks.pause(Duration(minutes: minutes));
          return ToolResult(minutes == 0
              ? 'webhooks resumed'
              : 'webhooks paused for $minutes min: their requests wait in the inbox; you get one line when it ends');
        case 'webhook_delete':
          return await webhooks.delete(n)
              ? ToolResult('deleted webhook ${Webhooks.normalizeName(n)}: its URL no longer works')
              : ToolResult.error('error: no webhook "$n"');
      }
    } on WebhookException catch (e) {
      return ToolResult.error('error: $e');
    }
    return ToolResult.error('error: unknown tool $name');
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
