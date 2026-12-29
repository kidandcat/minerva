import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../app/host_platform.dart';
import '../brain/brain_session.dart';
import 'mcp_oauth.dart';

/// An MCP server of a third party that Minerva uses through its own MCP server: a local command
/// (stdio) or a URL (streamable HTTP). Its config may hold `{{vault:name.field}}` placeholders, filled in only
/// when Minerva connects to it. An HTTP server without an Authorization header that asks for one
/// gets an OAuth sign-in ([McpOAuth]).
class ExternalMcpServer {
  const ExternalMcpServer({
    required this.name,
    this.description = '',
    this.command,
    this.args = const [],
    this.env = const {},
    this.cwd,
    this.url,
    this.headers = const {},
    this.oauthClientId,
    this.oauthClientSecret,
    this.oauthScope,
  });

  final String name;
  final String description;

  /// stdio: the command (a path, or a name on the login shell's PATH), its arguments, extra
  /// environment variables and working directory.
  final String? command;
  final List<String> args;
  final Map<String, String> env;
  final String? cwd;

  /// HTTP: the URL and the request headers.
  final String? url;
  final Map<String, String> headers;

  /// HTTP with OAuth: a client registered by hand, for authorization servers without dynamic
  /// registration (the secret as a placeholder), and the scope to ask for instead of the server's.
  final String? oauthClientId;
  final String? oauthClientSecret;
  final String? oauthScope;

  bool get isHttp => url != null;

  /// HTTP without its own Authorization header: a 401 from it starts an OAuth sign-in.
  bool get canSignIn => isHttp && !headers.keys.any((k) => k.toLowerCase() == 'authorization');

  static final validName = RegExp(r'^[A-Za-z0-9_-]{1,40}$');

  /// In the file's `mcpServers`, the same shape as Claude Code's and Cursor's configs.
  Map<String, Object?> toJson() => {
        if (isHttp) ...{
          'type': 'http',
          'url': url,
          if (headers.isNotEmpty) 'headers': headers,
          if (oauthClientId != null || oauthClientSecret != null || oauthScope != null)
            'oauth': {
              if (oauthClientId != null) 'clientId': oauthClientId,
              if (oauthClientSecret != null) 'clientSecret': oauthClientSecret,
              if (oauthScope != null) 'scope': oauthScope,
            },
        } else ...{
          'type': 'stdio',
          'command': command,
          if (args.isNotEmpty) 'args': args,
          if (env.isNotEmpty) 'env': env,
          if (cwd != null) 'cwd': cwd,
        },
        if (description.isNotEmpty) 'description': description,
      };

  static ExternalMcpServer fromJson(String name, Map<String, dynamic> m) {
    Map<String, String> strings(Object? o) =>
        o is Map ? {for (final e in o.entries) '${e.key}': '${e.value}'} : const {};
    final url = m['url'] as String?;
    final oauth = m['oauth'] is Map ? (m['oauth'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    return ExternalMcpServer(
      name: name,
      description: m['description'] as String? ?? '',
      command: url == null ? m['command'] as String? : null,
      args: [for (final a in m['args'] as List? ?? const []) '$a'],
      env: strings(m['env']),
      cwd: m['cwd'] as String?,
      url: url,
      headers: strings(m['headers']),
      oauthClientId: oauth['clientId'] as String?,
      oauthClientSecret: oauth['clientSecret'] as String?,
      oauthScope: oauth['scope'] as String?,
    );
  }

  /// One line for lists: what runs, with the placeholders as they are (never secret values).
  String get summary => isHttp ? 'http $url' : 'stdio ${[command, ...args].join(' ')}';
}

/// The external MCP servers Minerva has, saved in `<dataDir>/mcp_servers.json` (mode 0600), and
/// their connections, opened on first use and kept until the server is removed or exits.
///
/// They are proxied rather than handed to the brain's agent CLI: every provider (Claude Code,
/// Antigravity, Codex) and every worker reaches them through Minerva's own tools, a server added
/// or removed works at once without restarting the conversation, and the vault's secrets are
/// filled in here, never written to an agent's config or command line.
class ExternalMcp extends ChangeNotifier {
  ExternalMcp(this.path, {required this.fill, this.oauth, this.onSignIn}) {
    oauth?.onLoginDone = _loginDone;
  }

  final String path;

  /// Replaces `{{vault:name.field}}` placeholders by their values; throws on unknown ones.
  final String Function(String text) fill;

  /// OAuth sign-ins of HTTP servers (none: such servers just fail with their 401).
  final McpOAuth? oauth;

  /// Told (for the brain) when a sign-in started by a 401 ends, worked or not.
  final void Function(String text)? onSignIn;

  static const connectTimeout = Duration(seconds: 90);
  static const callTimeout = Duration(minutes: 5);

  final _servers = <String, ExternalMcpServer>{};
  final _connections = <String, _Connection>{};
  final _connecting = <String, Future<_Connection>>{};
  final _errors = <String, String>{};

  List<ExternalMcpServer> get servers => [..._servers.values];
  ExternalMcpServer? operator [](String name) => _servers[name];

  /// The tools of [name] while it is connected, else null.
  List<Tool>? toolsOf(String name) => _connections[name]?.tools;

  /// Why the last connection to [name] failed, or null.
  String? errorOf(String name) => _errors[name];

  /// [name]'s OAuth sign-in in one line, or null when it has none.
  String? authOf(String name) {
    final s = _servers[name];
    return s == null || !s.canSignIn ? null : oauth?.status(name, s.url!);
  }

  /// The link of [name]'s sign-in waiting in the browser, or null.
  Uri? signInLinkOf(String name) => oauth?.loginOf(name)?.link;

  /// The servers for the brain's prompt (empty when there are none).
  String promptSection() {
    if (_servers.isEmpty) return '';
    return [
      'External MCP servers (their tools through mcp_tools and mcp_call):',
      for (final s in _servers.values) '- ${s.name}${s.description.isEmpty ? '' : ': ${s.description}'}',
    ].join('\n');
  }

  Future<void> load() async {
    try {
      final f = File(path);
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final servers = m['mcpServers'];
      if (servers is! Map) return;
      for (final e in servers.entries) {
        if (e.value is Map && ExternalMcpServer.validName.hasMatch('${e.key}')) {
          _servers['${e.key}'] = ExternalMcpServer.fromJson('${e.key}', (e.value as Map).cast<String, dynamic>());
        }
      }
    } catch (e) {
      debugPrint('mcp: could not read $path: $e');
    }
  }

  Future<void> _save() async {
    final json = const JsonEncoder.withIndent('  ').convert({
      'mcpServers': {for (final s in _servers.values) s.name: s.toJson()},
    });
    // Owner-only before anything is written to it: headers and env may hold secrets.
    final tmp = File('$path.tmp');
    await tmp.writeAsString('');
    await HostPlatform.restrictFile(tmp.path);
    await tmp.writeAsString(json, flush: true);
    await tmp.rename(path);
  }

  /// Adds [server], or replaces the one with its name (its connection is closed).
  Future<void> add(ExternalMcpServer server) async {
    if (!ExternalMcpServer.validName.hasMatch(server.name)) {
      throw ArgumentError('the name must be 1-40 letters, digits, _ or -');
    }
    if ((server.command == null) == (server.url == null)) throw ArgumentError('give either command or url');
    final twin = _servers.keys.where((n) => n != server.name && n.toLowerCase() == server.name.toLowerCase());
    if (twin.isNotEmpty) throw ArgumentError('there is already a server named "${twin.first}"');
    final old = _servers[server.name];
    await _disconnect(server.name);
    // A sign-in belongs to its URL: another URL (or a server that no longer signs in) drops it.
    if (old != null && (old.url != server.url || !server.canSignIn)) await oauth?.forget(server.name);
    _servers[server.name] = server;
    await _save();
    notifyListeners();
  }

  /// Removes [name] and closes its connection; false when there was none.
  Future<bool> remove(String name) async {
    if (_servers.remove(name) == null) return false;
    await _disconnect(name);
    await oauth?.forget(name);
    await _save();
    notifyListeners();
    return true;
  }

  /// The tools of [name], connecting first if needed ([refresh]: asks the server again).
  Future<List<Tool>> tools(String name, {bool refresh = false}) async {
    final c = await _connection(name);
    if (refresh || c.tools == null) c.tools = await _listTools(c.client);
    return c.tools!;
  }

  /// Calls [tool] of [name] with [arguments] (their placeholders filled in).
  Future<CallToolResult> call(String name, String tool, Map<String, dynamic> arguments) async {
    var c = await _connection(name);
    final args = (_fillAll(arguments) as Map).cast<String, dynamic>();
    Future<CallToolResult> run() => c.client.callTool(CallToolRequest(name: tool, arguments: args),
        options: const RequestOptions(timeout: callTimeout, resetTimeoutOnProgress: true));
    try {
      return await run();
    } catch (e) {
      // The token stopped working mid-session (revoked, or expired early): connected again,
      // which renews it or asks for a new sign-in.
      if (!_isUnauthorized(e) || _servers[name]?.canSignIn != true || oauth == null) rethrow;
      await _disconnect(name);
      c = await _connection(name);
      return run();
    }
  }

  Object? _fillAll(Object? v) => switch (v) {
        String s => fill(s),
        Map m => {for (final e in m.entries) '${e.key}': _fillAll(e.value)},
        List l => [for (final x in l) _fillAll(x)],
        _ => v,
      };

  Future<_Connection> _connection(String name) {
    final open = _connections[name];
    if (open != null) return Future.value(open);
    final server = _servers[name];
    if (server == null) throw ArgumentError('no MCP server named "$name" (mcp_list shows them)');
    // A block, not an arrow: whenComplete would wait for the removed future, that is, itself.
    return _connecting[name] ??= _open(server).whenComplete(() {
      _connecting.remove(name);
    });
  }

  static bool _isUnauthorized(Object e) => e is UnauthorizedError || e is _Unauthorized || '$e'.contains('Unauthorized');

  /// Connects to [s]; a server that wants a sign-in gets its token renewed once, and then a new
  /// sign-in in the browser (the error says so, with its link).
  Future<_Connection> _open(ExternalMcpServer s) async {
    final auth = oauth;
    if (auth == null || !s.canSignIn) return _connect(s);
    try {
      return await _connect(s);
    } on _Unauthorized {
      final record = auth.recordOf(s.name, s.url!);
      if (record?.refreshToken != null) {
        try {
          if (await auth.refresh(s.name, s.url!) != null) return await _connect(s);
        } on _Unauthorized {
          // Refused even with a fresh token: sign in again.
        } on OAuthException catch (e) {
          _errors[s.name] = 'its sign-in could not be renewed now: $e';
          notifyListeners();
          throw StateError('could not connect to MCP server "${s.name}": ${_errors[s.name]}');
        }
      }
      throw await _needsSignIn(s);
    }
  }

  Future<StateError> _needsSignIn(ExternalMcpServer s) async {
    String why;
    try {
      final link = await oauth!.startLogin(OAuthTarget(
        s.name,
        id: s.url!,
        url: fill(s.url!),
        clientId: s.oauthClientId == null ? null : fill(s.oauthClientId!),
        clientSecret: s.oauthClientSecret == null ? null : fill(s.oauthClientSecret!),
        scope: s.oauthScope,
      ));
      why = 'needs an OAuth sign-in: Minerva opened its sign-in page in the default browser ($link). Ask the '
          'user to sign in there; it connects by itself when they finish (a "[mcp]" message says so, and '
          'mcp_list shows the state)';
    } catch (e) {
      why = 'needs an OAuth sign-in, but it could not start: $e';
    }
    _errors[s.name] = why;
    notifyListeners();
    return StateError('MCP server "${s.name}" $why');
  }

  void _loginDone(String name, String? error) {
    final s = _servers[name];
    if (s == null) return;
    if (error != null) {
      _errors[name] = 'its OAuth sign-in failed: $error';
      notifyListeners();
      onSignIn?.call('[mcp] The OAuth sign-in to the MCP server $name failed: $error. Another mcp_tools or '
          'mcp_call opens the sign-in page again.');
      return;
    }
    _errors.remove(name);
    notifyListeners();
    unawaited(() async {
      try {
        await _disconnect(name);
        final tools = await this.tools(name);
        onSignIn?.call('[mcp] Signed in to the MCP server $name; its ${tools.length} tools are ready: '
            '${tools.map((t) => t.name).join(', ')}.');
      } catch (e) {
        onSignIn?.call('[mcp] Signed in to the MCP server $name, but connecting to it failed: $e');
      }
    }());
  }

  Future<_Connection> _connect(ExternalMcpServer s) async {
    // A stdio server goes straight to `initialize`: the `server/discover` probe gives up after 5 s,
    // and a server still starting (a first `npx`, `dart run` building) then answers it late and
    // rejects the `initialize` that follows.
    final client = McpClient(const Implementation(name: 'minerva', version: '0.1.0'),
        options: s.isHttp ? null : const McpClientOptions(useServerDiscover: false));
    final Transport transport;
    if (s.isHttp) {
      final auth = oauth;
      transport = StreamableHttpClientTransport(
        Uri.parse(fill(s.url!)),
        opts: StreamableHttpClientTransportOptions(
          requestInit: {
            'headers': {for (final e in s.headers.entries) e.key: fill(e.value)},
          },
          // Asked before every request, so a token about to expire is renewed in time.
          authProvider: auth != null && s.canSignIn ? _TokenProvider(() => auth.accessToken(s.name, s.url!)) : null,
        ),
      );
    } else {
      final env = await loginEnvironment();
      for (final e in s.env.entries) {
        env[e.key] = fill(e.value);
      }
      final command = fill(s.command!);
      final exe = HostPlatform.hasPathSeparator(command) ? command : findExecutable(command, HostPlatform.pathValue(env));
      if (exe == null) throw StateError('could not connect to MCP server "${s.name}": `$command` not found');
      final isolated = HostPlatform.isolateProcess(exe, [for (final a in s.args) fill(a)], env: env);
      transport = StdioClientTransport(StdioServerParameters(
        command: isolated.executable,
        args: isolated.args,
        environment: env,
        includeParentEnvironment: false,
        stderrMode: ProcessStartMode.normal,
        workingDirectory: s.cwd == null ? HostPlatform.homeDir() : fill(s.cwd!),
        restartOnUnexpectedExit: false,
      ));
    }
    final stderr = StringBuffer();
    StreamSubscription<String>? stderrSub;
    try {
      final connected = client.connect(transport);
      if (transport is StdioClientTransport) {
        stderrSub = transport.stderr?.transform(utf8.decoder).listen((t) {
          stderr.write(t);
          if (stderr.length > 4000) {
            final tail = stderr.toString().substring(stderr.length - 2000);
            stderr
              ..clear()
              ..write(tail);
          }
        }, onError: (_) {});
      }
      await connected.timeout(connectTimeout);
      final c = _Connection(client, stderrSub);
      transport.onclose = () {
        // It exited or its session ended: the next use connects again.
        if (_connections[s.name] == c) _connections.remove(s.name);
        unawaited(c.stderr?.cancel());
      };
      c.tools = await _listTools(client);
      _connections[s.name] = c;
      _errors.remove(s.name);
      notifyListeners();
      return c;
    } catch (e) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      unawaited(stderrSub?.cancel());
      unawaited(client.close().catchError((_) {}));
      var tail = stderr.toString().trim();
      if (tail.length > 1500) tail = tail.substring(tail.length - 1500);
      if (_isUnauthorized(e) && oauth != null && s.canSignIn) throw const _Unauthorized();
      final why = '${e is TimeoutException ? 'no answer in ${connectTimeout.inSeconds} s' : e}'
          '${tail.isEmpty ? '' : '\nstderr: $tail'}';
      _errors[s.name] = why;
      notifyListeners();
      throw StateError('could not connect to MCP server "${s.name}": $why');
    }
  }

  static Future<List<Tool>> _listTools(McpClient client) async {
    final tools = <Tool>[];
    String? cursor;
    do {
      final r = await client.listTools(params: cursor == null ? null : ListToolsRequest(cursor: cursor));
      tools.addAll(r.tools);
      cursor = r.nextCursor;
    } while (cursor != null && tools.length < 1000);
    return tools;
  }

  Future<void> _disconnect(String name) async {
    _errors.remove(name);
    final c = _connections.remove(name);
    if (c == null) return;
    unawaited(c.stderr?.cancel());
    try {
      await c.client.close();
    } catch (_) {}
  }

  Future<void> closeAll() async {
    oauth?.cancelAll();
    for (final name in [..._connections.keys]) {
      await _disconnect(name);
    }
  }
}

/// The server answered 401 (or 403 insufficient_scope).
class _Unauthorized implements Exception {
  const _Unauthorized();
}

/// Hands the transport the server's current access token (none: the request goes without, and
/// the server's 401 starts a sign-in).
class _TokenProvider implements OAuthClientProvider {
  _TokenProvider(this.token);

  final Future<String?> Function() token;

  @override
  Future<OAuthTokens?> tokens() async {
    try {
      final t = await token();
      return t == null ? null : OAuthTokens(accessToken: t);
    } catch (e) {
      debugPrint('mcp oauth: no token: $e');
      return null;
    }
  }

  @override
  Future<void> redirectToAuthorization() async {}
}

class _Connection {
  _Connection(this.client, this.stderr);

  final McpClient client;
  final StreamSubscription<String>? stderr;
  List<Tool>? tools;
}
