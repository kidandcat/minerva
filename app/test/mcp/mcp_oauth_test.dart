import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/mcp/external_mcp.dart';
import 'package:minerva/mcp/mcp_oauth.dart';
import 'package:minerva/mcp/mcp_tools.dart';
import 'package:minerva/vault/vault.dart';

/// An MCP server behind OAuth, with its own authorization server (one HTTP server for both, like
/// a small SaaS): protected resource metadata, RFC 8414 metadata, dynamic registration, PKCE,
/// rotating refresh tokens and revocation.
class FakeOAuthServer {
  late HttpServer _server;
  String get base => 'http://127.0.0.1:${_server.port}';
  String get mcpUrl => '$base/mcp';

  final registrations = <Map<String, dynamic>>[];
  final revoked = <String>[];
  final grants = <String>[];
  int _n = 0;
  String? access;
  String? refresh;
  String? _challenge;
  String? _redirect;
  String? _clientId;
  bool dynamicRegistration = true;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  /// The server forgets the access token (revoked early) or every token.
  void revokeAccess() => access = null;
  void revokeAll() => access = refresh = null;

  Future<void> _json(HttpResponse res, Object body, {int status = 200}) async {
    res
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await res.close();
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final path = req.uri.path;
    final body = await utf8.decodeStream(req);
    switch ((req.method, path)) {
      case ('GET', '/.well-known/oauth-protected-resource/mcp'):
        return _json(res, {
          'resource': mcpUrl,
          'authorization_servers': [base],
          'scopes_supported': ['mcp:tools'],
        });
      case ('GET', '/.well-known/oauth-authorization-server'):
        return _json(res, {
          'issuer': base,
          'authorization_endpoint': '$base/authorize',
          'token_endpoint': '$base/token',
          if (dynamicRegistration) 'registration_endpoint': '$base/register',
          'revocation_endpoint': '$base/revoke',
          'code_challenge_methods_supported': ['S256'],
          'token_endpoint_auth_methods_supported': ['none'],
          'authorization_response_iss_parameter_supported': true,
        });
      case ('POST', '/register'):
        final m = jsonDecode(body) as Map<String, dynamic>;
        registrations.add(m);
        _clientId = 'client-${registrations.length}';
        return _json(res, {'client_id': _clientId, 'token_endpoint_auth_method': 'none'}, status: 201);
      case ('GET', '/authorize'):
        final q = req.uri.queryParameters;
        if (q['client_id'] != _clientId ||
            q['code_challenge_method'] != 'S256' ||
            q['resource'] != mcpUrl ||
            q['scope'] != 'mcp:tools' ||
            q['response_type'] != 'code') {
          return _json(res, {'error': 'invalid_request'}, status: 400);
        }
        _challenge = q['code_challenge'];
        _redirect = q['redirect_uri'];
        final back = Uri.parse(_redirect!)
            .replace(queryParameters: {'code': 'the-code', 'state': q['state']!, 'iss': base});
        res
          ..statusCode = 302
          ..headers.set('Location', back.toString());
        return res.close();
      case ('POST', '/token'):
        final f = Uri.splitQueryString(body);
        grants.add(f['grant_type']!);
        if (f['client_id'] != _clientId || f['resource'] != mcpUrl) {
          return _json(res, {'error': 'invalid_client'}, status: 401);
        }
        if (f['grant_type'] == 'authorization_code') {
          final hash = await Sha256().hash(ascii.encode(f['code_verifier'] ?? ''));
          final challenge = base64Url.encode(hash.bytes).replaceAll('=', '');
          if (f['code'] != 'the-code' || challenge != _challenge || f['redirect_uri'] != _redirect) {
            return _json(res, {'error': 'invalid_grant'}, status: 400);
          }
        } else if (f['grant_type'] != 'refresh_token' || refresh == null || f['refresh_token'] != refresh) {
          return _json(res, {'error': 'invalid_grant', 'error_description': 'refresh token unknown'}, status: 400);
        }
        _n++;
        access = 'access-token-$_n-xyz';
        refresh = 'refresh-token-$_n-xyz';
        return _json(res, {'access_token': access, 'refresh_token': refresh, 'token_type': 'Bearer', 'expires_in': 3600});
      case ('POST', '/revoke'):
        revoked.add(Uri.splitQueryString(body)['token']!);
        res.statusCode = 200;
        return res.close();
      case (_, '/mcp'):
        if (access == null || req.headers.value('authorization') != 'Bearer $access') {
          res
            ..statusCode = 401
            ..headers.set('WWW-Authenticate',
                'Bearer resource_metadata="$base/.well-known/oauth-protected-resource/mcp", scope="mcp:tools"');
          return res.close();
        }
        if (req.method != 'POST') {
          res.statusCode = req.method == 'DELETE' ? 200 : 405;
          return res.close();
        }
        final m = jsonDecode(body) as Map<String, dynamic>;
        if (m['id'] == null) {
          res.statusCode = 202;
          return res.close();
        }
        if (!const ['initialize', 'tools/list', 'tools/call', 'ping'].contains(m['method'])) {
          return _json(res, {
            'jsonrpc': '2.0',
            'id': m['id'],
            'error': {'code': -32601, 'message': 'Method not found'},
          });
        }
        final Object result = switch (m['method']) {
          'initialize' => {
              'protocolVersion': (m['params'] as Map)['protocolVersion'],
              'capabilities': {'tools': {}},
              'serverInfo': {'name': 'fake', 'version': '1'},
            },
          'tools/list' => {
              'tools': [
                {
                  'name': 'whoami',
                  'description': 'Says who you are.',
                  'inputSchema': {'type': 'object', 'properties': {}},
                },
              ],
            },
          'tools/call' => {
              'content': [
                {'type': 'text', 'text': 'you are signed in'},
              ],
            },
          _ => {},
        };
        return _json(res, {'jsonrpc': '2.0', 'id': m['id'], 'result': result});
      default:
        res.statusCode = 404;
        return res.close();
    }
  }
}

void main() {
  late Directory dir;
  late FakeOAuthServer server;
  late Vault vault;
  late McpOAuth oauth;
  late ExternalMcp mcp;
  late McpTools tools;
  late List<String> notices;
  late List<Uri> opened;
  late List<String> pages;
  var now = DateTime(2026, 11, 29, 12);

  /// The user's browser: follows the authorization page's redirect back to Minerva.
  Future<void> browse(Uri link) async {
    opened.add(link);
    final client = HttpClient();
    try {
      final req = await client.getUrl(link)..followRedirects = false;
      final res = await req.close();
      await res.drain<void>();
      final back = res.headers.value('location');
      if (back == null) return;
      final cb = await (await client.getUrl(Uri.parse(back))).close();
      pages.add(await utf8.decodeStream(cb));
    } finally {
      client.close();
    }
  }

  Future<String> nextNotice() async {
    for (var i = 0; i < 200 && notices.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(notices, isNotEmpty, reason: 'no [mcp] notice');
    return notices.removeAt(0);
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('mcp_oauth_test');
    server = FakeOAuthServer();
    await server.start();
    vault = await Vault.open('${dir.path}/vault');
    notices = [];
    opened = [];
    pages = [];
    now = DateTime(2026, 11, 29, 12);
    oauth = McpOAuth(VaultOAuthStore(vault), openBrowser: (link) async => unawaited(browse(link)), preferredPort: 0)
      ..now = () => now;
    mcp = ExternalMcp('${dir.path}/mcp_servers.json', fill: vault.substitute, oauth: oauth, onSignIn: notices.add);
    tools = McpTools(mcp);
  });

  tearDown(() async {
    await mcp.closeAll();
    await server.stop();
    dir.deleteSync(recursive: true);
  });

  test('a server that answers 401 gets a browser sign-in, then its tools work and the tokens are sealed in the vault',
      () async {
    final added = await tools.call('mcp_add', {'name': 'melso', 'url': server.mcpUrl});
    expect(added.isError, isFalse, reason: added.text);
    expect(added.text, contains('needs an OAuth sign-in'));
    expect(added.text, contains('${server.base}/authorize?'));

    expect(await nextNotice(), '[mcp] Signed in to the MCP server melso; its 1 tools are ready: whoami.');
    expect(pages.single, contains('Signed in'));
    expect(pages.single, isNot(contains('the-code')));

    // Registered once, as a native public client with the loopback redirect.
    final reg = server.registrations.single;
    expect(reg['token_endpoint_auth_method'], 'none');
    expect(reg['application_type'], 'native');
    expect((reg['redirect_uris'] as List).single, startsWith('http://127.0.0.1:'));
    expect((reg['redirect_uris'] as List).single, endsWith('/callback'));
    expect(opened.single.queryParameters['code_challenge_method'], 'S256');

    final r = await tools.call('mcp_call', {'server': 'melso', 'tool': 'whoami'});
    expect(r.text, 'you are signed in');

    final listed = (await tools.call('mcp_list', {})).text;
    expect(listed, contains('OAuth: signed in (access token valid for 60 min, renews by itself)'));
    expect(listed, contains('connected, 1 tools: whoami'));

    // In the vault as secret fields (scrubbed from results), never in the servers file nor in plain.
    final cred = vault[VaultOAuthStore.credentialName('melso')]!;
    expect({for (final f in cred.fields) f.name: f.secret},
        {'meta': false, 'client_id': false, 'access_token': true, 'refresh_token': true});
    expect(vault.scrub('token ${server.access}'), 'token {{' 'vault:mcp-oauth-melso.access_token}}');
    expect(File('${dir.path}/mcp_servers.json').readAsStringSync(), isNot(contains('token-')));
    expect(utf8.decode(File('${dir.path}/vault/vault.bin').readAsBytesSync(), allowMalformed: true),
        isNot(contains('token-')));

    // A fresh start reads the sign-in back: no new login.
    final again = ExternalMcp('${dir.path}/mcp_servers.json',
        fill: vault.substitute, oauth: McpOAuth(VaultOAuthStore(await Vault.open('${dir.path}/vault'))));
    await again.load();
    expect((await again.tools('melso')).single.name, 'whoami');
    await again.closeAll();
    expect(opened, hasLength(1));
  });

  test('an expiring token renews by itself, a revoked one renews on the 401, and a lost sign-in asks again',
      () async {
    await tools.call('mcp_add', {'name': 'melso', 'url': server.mcpUrl});
    await nextNotice();
    expect(server.grants, ['authorization_code']);

    // About to expire: renewed before the request, with the rotated refresh token.
    now = now.add(const Duration(minutes: 59, seconds: 30));
    expect((await tools.call('mcp_call', {'server': 'melso', 'tool': 'whoami'})).text, 'you are signed in');
    expect(server.grants, ['authorization_code', 'refresh_token']);
    expect(server.access, endsWith('-2-xyz'));

    // Revoked early: the 401 renews it once and the call goes through.
    server.revokeAccess();
    expect((await tools.call('mcp_call', {'server': 'melso', 'tool': 'whoami'})).text, 'you are signed in');
    expect(server.grants.last, 'refresh_token');
    expect(opened, hasLength(1));

    // Everything revoked: renewing fails, so it signs in again in the browser.
    server.revokeAll();
    final r = await tools.call('mcp_call', {'server': 'melso', 'tool': 'whoami'});
    expect(r.isError, isTrue);
    expect(r.text, contains('needs an OAuth sign-in'));
    expect(await nextNotice(), contains('Signed in to the MCP server melso'));
    expect(opened, hasLength(2));
    expect(server.registrations, hasLength(2), reason: 'a new loopback port registers again');
    expect((await tools.call('mcp_call', {'server': 'melso', 'tool': 'whoami'})).text, 'you are signed in');
  });

  test('removing the server deletes its sign-in for good and revokes its tokens', () async {
    await tools.call('mcp_add', {'name': 'melso', 'url': server.mcpUrl});
    await nextNotice();
    final refresh = server.refresh, access = server.access;
    expect((await tools.call('mcp_remove', {'name': 'melso'})).text, 'removed MCP server melso');
    expect(vault[VaultOAuthStore.credentialName('melso')], isNull);
    expect(vault.trash, isEmpty);
    for (var i = 0; i < 100 && server.revoked.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(server.revoked, [refresh, access]);
  });

  test('a sign-in refused in the browser is told, and an unknown callback is ignored', () async {
    final link = Completer<Uri>();
    final refusing = McpOAuth(VaultOAuthStore(vault), preferredPort: 0, openBrowser: (l) async => link.complete(l));
    final failures = <String>[];
    final m = ExternalMcp('${dir.path}/other.json', fill: vault.substitute, oauth: refusing, onSignIn: failures.add);
    await m.add(ExternalMcpServer(name: 'melso', url: server.mcpUrl));
    await expectLater(m.tools('melso'), throwsA(isA<StateError>()));
    final l = await link.future;
    final redirect = Uri.parse(l.queryParameters['redirect_uri']!);
    final client = HttpClient();
    Future<String> visit(Map<String, String> q) async =>
        utf8.decodeStream(await (await client.getUrl(redirect.replace(queryParameters: q))).close());
    expect(await visit({'code': 'x', 'state': 'forged'}), contains('not waiting for this sign-in'));
    expect(m.authOf('melso'), startsWith('sign-in waiting in the browser'));
    expect(await visit({'error': 'access_denied', 'state': l.queryParameters['state']!, 'iss': server.base}), contains('cancelled'));
    client.close();
    for (var i = 0; i < 100 && failures.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(failures.single, contains('failed: the sign-in was refused (access_denied)'));
    expect(m.authOf('melso'), contains('sign-in needed'));
    await m.closeAll();
  });

  test('an authorization server without dynamic registration needs a client id', () async {
    server.dynamicRegistration = false;
    final r = await tools.call('mcp_add', {'name': 'melso', 'url': server.mcpUrl});
    expect(r.isError, isTrue);
    expect(r.text, contains('no dynamic client registration'));
    expect(opened, isEmpty);
  });

  test('a server with its own Authorization header never signs in', () {
    expect(const ExternalMcpServer(name: 'a', url: 'https://x', headers: {'authorization': 'Bearer t'}).canSignIn,
        isFalse);
    expect(const ExternalMcpServer(name: 'a', url: 'https://x').canSignIn, isTrue);
    expect(const ExternalMcpServer(name: 'a', command: 'x').canSignIn, isFalse);
  });
}
