import '../mcp/display_mcp_server.dart';
import '../tools/tool_provider.dart';
import 'filter.dart';
import 'signing.dart';
import 'webhooks.dart';

/// The webhooks' brain tools: webhook_list, and webhook, whose actions create one (a fresh secret
/// URL for one sender), change what one is for, how its sender signs, its direct project or
/// deterministic filters, give one a new URL, pause them all, delete (revoke) one, or simulate a
/// request (`test`). The registry stays on this Mac (see [Webhooks]).
class WebhookTools extends ToolProvider {
  WebhookTools(this.webhooks);

  final Webhooks webhooks;

  @override
  final List<McpTool> tools = const [tool, _listTool];

  static const tool = McpTool(
    'webhook',
    'Webhooks per sender. create: new secret URL (only for that sender); project routes to a project worker '
        '(not voice); filters are JSON Pointer rules evaluated at 0 tokens (e.g. ["/type == email.received"] or '
        '{pointer,op,value} with eq/neq/regex/not_regex/contains/in/exists). update: change description/signing/'
        'project/filters ("" or [] clears); URL stays. rotate: new URL. pause: hold minutes (0 resumes). '
        'delete: revoke. test: simulate request (dry-run; dispatch true runs filters+routing).',
    {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['create', 'update', 'rotate', 'pause', 'delete', 'test'],
        },
        'name': {'type': 'string', 'description': 'Slug, e.g. github.'},
        'description': {'type': 'string', 'description': 'Rules sent with each request.'},
        'project': {'type': 'string', 'description': 'Project folder for direct worker; "" clears.'},
        'filters': {
          'type': 'array',
          'items': {},
          'description': 'JSON Pointer rules (AND, 0 tokens); [] clears.',
        },
        'signing_scheme': {
          'type': 'string',
          'enum': ['svix', 'hmac-sha256', 'none'],
          'description': 'Signature check: svix, hmac-sha256 or none.',
        },
        'signing_secret': {'type': 'string', 'description': 'Vault ref name.field.'},
        'signing_header': {'type': 'string', 'description': 'hmac-sha256 header.'},
        'minutes': {'type': 'integer', 'description': 'pause: 0..1440.'},
        'body': {'type': 'string', 'description': 'test: JSON/text payload.'},
        'headers': {'type': 'object', 'description': 'test: request headers.'},
        'method': {'type': 'string', 'description': 'test: HTTP method.'},
        'path': {'type': 'string', 'description': 'test: sub-path.'},
        'dispatch': {'type': 'boolean', 'description': 'test: true runs matching target.'},
      },
      'required': ['action'],
    },
    annotations: McpToolAnnotations(
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    ),
  );

  static const _listTool = McpTool(
      'webhook_list',
      'Webhooks: name, description, date, signing, project, filters and URL (key hidden: shown in full only on create or '
          'rotate).',
      {
    'type': 'object',
    'properties': {},
  },
    annotations: McpToolAnnotations(
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
  );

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
          final (filters, filterErr) = _filters(args);
          if (filterErr != null) return ToolResult.error('error: $filterErr');
          final h = await webhooks.create(
            n,
            description: '${args['description'] ?? ''}',
            signing: signing?.$1,
            project: args.containsKey('project') && args['project'] != null ? '${args['project']}' : null,
            filters: filters ?? const [],
          );
          return ToolResult(
            'created webhook ${h.name}: ${webhooks.urlOf(h)}\n'
            'Status: ${webhooks.status}. '
            '${h.project == null ? 'Requests to it arrive as "[webhook ${h.name}] …".' : 'Matching requests start a worker in project ${h.project}.'}',
          );
        case 'update':
          final signing = _signing(args);
          if (signing case (_, final String error)) return ToolResult.error('error: $error');
          final (filters, filterErr) = _filters(args);
          if (filterErr != null) return ToolResult.error('error: $filterErr');
          final description = args['description'];
          final h = await webhooks.update(
            n,
            description: description is String ? description : null,
            signing: signing?.$1,
            unsigned: signing != null && signing.$1 == null,
            project: args.containsKey('project') && args['project'] != null ? '${args['project']}' : null,
            filters: filters,
          );
          return h == null
              ? ToolResult.error('error: no webhook "$n"')
              : ToolResult(
                  'updated webhook ${h.name}; its URL is unchanged. Signing: ${_signingText(webhooks, h)}'
                  '${h.project == null ? '' : '; project: ${h.project}'}'
                  '${h.filters.isEmpty ? '' : '; filters: ${h.filters.map((f) => f.toString()).join(', ')}'}',
                );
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
        case 'test':
          final rawHeaders = args['headers'];
          if (rawHeaders != null && rawHeaders is! Map) {
            return const ToolResult.error('error: headers must be an object');
          }
          final out = await webhooks.testWebhook(
            n,
            body: args['body'],
            headers: rawHeaders is Map ? Map<String, dynamic>.from(rawHeaders) : null,
            method: '${args['method'] ?? 'POST'}',
            path: '${args['path'] ?? '/'}',
            query: '${args['query'] ?? ''}',
            dispatch: args['dispatch'] == true,
          );
          return ToolResult(out);
      }
    } on WebhookException catch (e) {
      return ToolResult.error('error: $e');
    }
    return const ToolResult.error('error: action must be create, update, rotate, pause, delete or test');
  }

  /// Parses `args['filters']` when provided; `(null, null)` when omitted.
  static (List<WebhookFilter>?, String?) _filters(Map<String, dynamic> args) {
    if (!args.containsKey('filters') || args['filters'] == null) return (null, null);
    return WebhookFilter.parseList(args['filters']);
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
            '${webhooks.maskedUrlOf(h) ?? 'URL unknown until webhooks start'}; signing: ${_signingText(webhooks, h)}'
            '${h.project == null ? '' : '; project: ${h.project}'}'
            '${h.filters.isEmpty ? '' : '; filters: ${h.filters.map((f) => f.toString()).join(', ')}'}'
            '${webhooks.filteredCount(h.name) == 0 ? '' : '; filtered: ${webhooks.filteredCount(h.name)}'}',
      if (webhooks.pausedUntil case final until? when until.isAfter(DateTime.now()))
        'Paused until ${until.toIso8601String().substring(11, 16)}.',
      status,
    ].join('\n');
  }
}
