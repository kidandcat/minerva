import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:mcp_dart/mcp_dart.dart' show OAuthBearerChallengeParameters;

import '../app/host_platform.dart';
import '../vault/vault.dart';

/// A failed OAuth step. [transient]: the network or the server failed, the sign-in itself is
/// still good (try again later); otherwise the sign-in is gone or was never possible.
class OAuthException implements Exception {
  const OAuthException(this.message, {this.transient = false});

  final String message;
  final bool transient;

  @override
  String toString() => message;
}

/// What one MCP server's sign-in needs and holds: where its authorization server is, the client
/// Minerva is registered as there, and the tokens. [url] is the server's URL as saved (with its
/// placeholders), so a server re-added with another URL does not reuse them.
class OAuthRecord {
  const OAuthRecord({
    required this.url,
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.revocationEndpoint,
    required this.resource,
    this.scope,
    required this.clientId,
    this.clientSecret,
    this.authMethod = 'none',
    this.redirectUri,
    this.registered = false,
    this.accessToken,
    this.refreshToken,
    this.expiresAt,
  });

  final String url;
  final String issuer;
  final String authorizationEndpoint;
  final String tokenEndpoint;
  final String? revocationEndpoint;

  /// The RFC 8707 resource the tokens are for (the server's canonical URL).
  final String resource;
  final String? scope;

  final String clientId;
  final String? clientSecret;

  /// How the client authenticates at the token endpoint: none, client_secret_post or
  /// client_secret_basic.
  final String authMethod;

  /// The redirect URI the client was registered with (dynamic registration only).
  final String? redirectUri;

  /// The client came from dynamic registration (Minerva may register a new one), not from the
  /// server's config.
  final bool registered;

  final String? accessToken;
  final String? refreshToken;
  final DateTime? expiresAt;

  bool get signedIn => accessToken != null || refreshToken != null;

  OAuthRecord withTokens(String? access, String? refresh, DateTime? expires) => OAuthRecord(
        url: url,
        issuer: issuer,
        authorizationEndpoint: authorizationEndpoint,
        tokenEndpoint: tokenEndpoint,
        revocationEndpoint: revocationEndpoint,
        resource: resource,
        scope: scope,
        clientId: clientId,
        clientSecret: clientSecret,
        authMethod: authMethod,
        redirectUri: redirectUri,
        registered: registered,
        accessToken: access,
        refreshToken: refresh,
        expiresAt: expires,
      );

  /// Everything but the secrets, for the vault's plain `meta` field.
  Map<String, Object?> metaJson() => {
        'url': url,
        'issuer': issuer,
        'authorization_endpoint': authorizationEndpoint,
        'token_endpoint': tokenEndpoint,
        if (revocationEndpoint != null) 'revocation_endpoint': revocationEndpoint,
        'resource': resource,
        if (scope != null) 'scope': scope,
        'auth_method': authMethod,
        if (redirectUri != null) 'redirect_uri': redirectUri,
        'registered': registered,
        if (expiresAt != null) 'expires_at': expiresAt!.millisecondsSinceEpoch,
      };

  static OAuthRecord fromMeta(Map<String, Object?> m,
          {required String clientId, String? clientSecret, String? accessToken, String? refreshToken}) =>
      OAuthRecord(
        url: '${m['url']}',
        issuer: '${m['issuer']}',
        authorizationEndpoint: '${m['authorization_endpoint']}',
        tokenEndpoint: '${m['token_endpoint']}',
        revocationEndpoint: m['revocation_endpoint'] as String?,
        resource: '${m['resource']}',
        scope: m['scope'] as String?,
        clientId: clientId,
        clientSecret: clientSecret,
        authMethod: m['auth_method'] as String? ?? 'none',
        redirectUri: m['redirect_uri'] as String?,
        registered: m['registered'] == true,
        accessToken: accessToken,
        refreshToken: refreshToken,
        expiresAt: m['expires_at'] is num ? DateTime.fromMillisecondsSinceEpoch((m['expires_at'] as num).toInt()) : null,
      );
}

/// Where the sign-ins are kept, by server name.
abstract class OAuthStore {
  OAuthRecord? read(String server);
  Future<void> write(String server, OAuthRecord record);
  Future<void> delete(String server);
}

/// Sign-ins kept in Minerva's vault (encrypted, its key in the Keychain), one credential per
/// server named `mcp-oauth-<server>`. The tokens and the client secret are secret fields, so the
/// vault scrubs them from every tool result like any other secret; the rest is a plain `meta`.
class VaultOAuthStore implements OAuthStore {
  VaultOAuthStore(this.vault);

  final Vault vault;

  static String credentialName(String server) => 'mcp-oauth-${server.toLowerCase()}';

  @override
  OAuthRecord? read(String server) {
    final name = credentialName(server);
    final meta = vault.value(name, 'meta');
    final clientId = vault.value(name, 'client_id');
    if (meta == null || clientId == null) return null;
    try {
      return OAuthRecord.fromMeta((jsonDecode(meta) as Map).cast<String, Object?>(),
          clientId: clientId,
          clientSecret: vault.value(name, 'client_secret'),
          accessToken: vault.value(name, 'access_token'),
          refreshToken: vault.value(name, 'refresh_token'));
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String server, OAuthRecord r) => vault.save(
        credentialName(server),
        'OAuth sign-in of the MCP server $server (kept by Minerva; mcp_remove deletes it)',
        [
          VaultField('meta', jsonEncode(r.metaJson()), secret: false),
          VaultField('client_id', r.clientId, secret: false),
          if (r.clientSecret != null) VaultField('client_secret', r.clientSecret!),
          if (r.accessToken != null) VaultField('access_token', r.accessToken!),
          if (r.refreshToken != null) VaultField('refresh_token', r.refreshToken!),
        ],
        replace: true,
      );

  @override
  Future<void> delete(String server) => vault.delete(credentialName(server), trash: false);
}

/// The server to sign in to. [id] is its URL as saved (what the record is bound to), [url] the
/// same with its placeholders filled in (where requests go). The client fields come from the
/// server's config, for authorization servers without dynamic registration.
class OAuthTarget {
  const OAuthTarget(this.name, {required this.id, required this.url, this.clientId, this.clientSecret, this.scope});

  final String name;
  final String id;
  final String url;
  final String? clientId;
  final String? clientSecret;
  final String? scope;
}

/// A sign-in waiting for the user in the browser.
class OAuthLogin {
  OAuthLogin(this.link, this.started);

  final Uri link;
  final DateTime started;
  bool cancelled = false;
  _Callback? _callback;

  void cancel() {
    cancelled = true;
    _callback?.fail(const OAuthException('cancelled'));
  }
}

/// The MCP authorization spec on the client side (OAuth 2.1): protected resource metadata
/// (RFC 9728) found through the server's 401, authorization server metadata (RFC 8414 / OpenID
/// discovery), dynamic client registration (RFC 7591) when the server has it, and the
/// authorization code flow with PKCE S256 in the user's default browser, back to a loopback
/// redirect (RFC 8252) on 127.0.0.1. Tokens carry the resource indicator (RFC 8707), renew by
/// themselves before they expire, and a new sign-in is asked for only when renewing fails.
class McpOAuth {
  McpOAuth(this.store, {Future<void> Function(Uri link)? openBrowser, this.preferredPort = 28418, http.Client? client})
      : openBrowser = openBrowser ?? _openInBrowser,
        _http = client ?? http.Client();

  final OAuthStore store;
  final Future<void> Function(Uri link) openBrowser;

  /// The loopback port tried first, so a client registered by hand can name one exact redirect
  /// (many authorization servers compare the port). Any free port when it is taken.
  final int preferredPort;

  final http.Client _http;

  /// Told when a sign-in ends: [error] null when it worked.
  void Function(String server, String? error)? onLoginDone;

  static const loginTimeout = Duration(minutes: 10);
  static const requestTimeout = Duration(seconds: 20);
  static const refreshMargin = Duration(minutes: 1);
  static const callbackPath = '/callback';
  static const _maxBody = 1 << 20;

  /// The clock (tests move it).
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  final _refreshing = <String, Future<String?>>{};
  final _starting = <String, Future<Uri>>{};
  final _logins = <String, OAuthLogin>{};
  final _errors = <String, String>{};

  OAuthLogin? loginOf(String server) => _logins[server];

  /// The record of [server] when it belongs to the URL [id].
  OAuthRecord? recordOf(String server, String id) {
    final r = store.read(server);
    return r != null && r.url == id ? r : null;
  }

  /// One line about [server]'s sign-in for lists, or null when it has none.
  String? status(String server, String id) {
    final login = _logins[server];
    if (login != null) {
      final t = login.started;
      return 'sign-in waiting in the browser since '
          '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')} (link: ${login.link})';
    }
    final r = recordOf(server, id);
    final error = _errors[server];
    if (r != null && r.signedIn) {
      final exp = r.expiresAt;
      if (exp == null || r.refreshToken == null && exp.isAfter(now())) return 'signed in';
      final left = exp.difference(now());
      if (left.isNegative) {
        return r.refreshToken == null
            ? 'signed in, but the access token expired (the next use asks for a new sign-in)'
            : 'signed in (the access token renews on the next use)';
      }
      return 'signed in (access token valid for ${left.inMinutes} min, renews by itself)';
    }
    if (error != null) return 'sign-in needed: $error';
    if (r != null) return 'not signed in (mcp_tools opens the sign-in page)';
    return null;
  }

  // ---------------------------------------------------------------- tokens

  /// A usable access token for [server], renewed first when it is about to expire; null when
  /// there is no sign-in. When renewing fails only for now (network), the old token is returned.
  Future<String?> accessToken(String server, String id) async {
    final r = recordOf(server, id);
    if (r == null || !r.signedIn) return null;
    final exp = r.expiresAt;
    if (r.accessToken != null && (exp == null || exp.isAfter(now().add(refreshMargin)))) return r.accessToken;
    if (r.refreshToken == null) return r.accessToken;
    try {
      return await refresh(server, id);
    } on OAuthException catch (e) {
      if (e.transient) return r.accessToken;
      return null;
    }
  }

  /// Renews [server]'s access token with its refresh token: the new token, or null when the
  /// sign-in is gone (no refresh token, or the server refused it: the tokens are dropped and
  /// the next use asks for a new sign-in). Throws a transient [OAuthException] when the
  /// network or the server failed. One renewal at a time per server: refresh tokens may rotate.
  Future<String?> refresh(String server, String id) {
    // Blocks, not arrows: whenComplete would wait for the removed future, that is, itself.
    return _refreshing[server] ??= _refresh(server, id).whenComplete(() {
      _refreshing.remove(server);
    });
  }

  Future<String?> _refresh(String server, String id) async {
    final r = recordOf(server, id);
    final refreshToken = r?.refreshToken;
    if (r == null || refreshToken == null) return null;
    final http.Response res;
    try {
      res = await _tokenRequest(r, {
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
        'resource': r.resource,
      });
    } catch (e) {
      throw OAuthException('could not renew the token: ${_brief(e)}', transient: true);
    }
    if (res.statusCode == 200) {
      final t = _parseTokens(res);
      await store.write(server, r.withTokens(t.access, t.refresh ?? refreshToken, t.expires));
      _errors.remove(server);
      debugPrint('mcp oauth: $server: token renewed');
      return t.access;
    }
    final error = _oauthError(res);
    if (res.statusCode == 400 || res.statusCode == 401) {
      final code = '${_json(res)?['error'] ?? ''}';
      if (code == 'invalid_client' || code == 'unauthorized_client') {
        // The client is gone too: a dynamic one is registered again on the next sign-in.
        if (r.registered) {
          await store.delete(server);
        } else {
          await store.write(server, r.withTokens(null, null, null));
        }
      } else {
        await store.write(server, r.withTokens(null, null, null));
      }
      _errors[server] = 'the sign-in expired or was revoked ($error)';
      debugPrint('mcp oauth: $server: sign-in lost ($code)');
      return null;
    }
    throw OAuthException('could not renew the token: HTTP ${res.statusCode} $error', transient: true);
  }

  // ---------------------------------------------------------------- sign-in

  /// Starts a sign-in to [t] (or returns the one already waiting): finds its authorization
  /// server, registers Minerva as a client when needed, opens the authorization page in the
  /// default browser and returns its link. The rest happens when the browser comes back to the
  /// loopback redirect; [onLoginDone] tells how it ended.
  Future<Uri> startLogin(OAuthTarget t) {
    final waiting = _logins[t.name];
    if (waiting != null) return Future.value(waiting.link);
    return _starting[t.name] ??= _startLogin(t).whenComplete(() {
      _starting.remove(t.name);
    });
  }

  Future<Uri> _startLogin(OAuthTarget t) async {
    _errors.remove(t.name);
    final _Callback callback;
    final OAuthRecord record;
    final Uri link;
    final String verifier, state;
    try {
      final challenge = await _challenge(t.url);
      final (resource, issuer, prmScope) = await _protectedResource(t.url, challenge);
      final meta = await _authorizationServer(issuer);
      callback = await _Callback.bind(preferredPort);
      try {
        final scope = t.scope ?? challenge?.scope ?? prmScope;
        record = await _client(t, meta, resource: resource, scope: scope, redirectUri: callback.redirectUri);
        verifier = _random(32);
        state = _random(24);
        final challengeHash = await Sha256().hash(ascii.encode(verifier));
        final endpoint = Uri.parse(record.authorizationEndpoint);
        link = endpoint.replace(queryParameters: {
          ...endpoint.queryParameters,
          'response_type': 'code',
          'client_id': record.clientId,
          'redirect_uri': callback.redirectUri,
          'code_challenge': _base64Url(challengeHash.bytes),
          'code_challenge_method': 'S256',
          'state': state,
          if (record.scope != null && record.scope!.isNotEmpty) 'scope': record.scope!,
          'resource': record.resource,
        });
        callback.expect(state,
            issuer: meta.issuer, issRequired: meta.json['authorization_response_iss_parameter_supported'] == true);
      } catch (_) {
        await callback.close();
        rethrow;
      }
    } catch (e) {
      _errors[t.name] = 'the sign-in could not start: ${_brief(e)}';
      rethrow;
    }
    final login = OAuthLogin(link, now()).._callback = callback;
    _logins[t.name] = login;
    unawaited(_finishLogin(t, record, callback, verifier, login));
    try {
      await openBrowser(link);
    } catch (e) {
      debugPrint('mcp oauth: could not open the browser: $e');
    }
    debugPrint('mcp oauth: ${t.name}: sign-in started (${Uri.parse(record.authorizationEndpoint).origin})');
    return link;
  }

  Future<void> _finishLogin(OAuthTarget t, OAuthRecord r, _Callback callback, String verifier, OAuthLogin login) async {
    String? error;
    try {
      final code = await callback.code.timeout(loginTimeout,
          onTimeout: () => throw OAuthException('nobody signed in within ${loginTimeout.inMinutes} minutes'));
      final http.Response res;
      try {
        res = await _tokenRequest(r, {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': callback.redirectUri,
          'code_verifier': verifier,
          'resource': r.resource,
        });
      } catch (e) {
        throw OAuthException('the token request failed: ${_brief(e)}');
      }
      if (res.statusCode != 200) throw OAuthException('the token request failed: HTTP ${res.statusCode} ${_oauthError(res)}');
      final tokens = _parseTokens(res);
      if (login.cancelled) return;
      await store.write(t.name, r.withTokens(tokens.access, tokens.refresh, tokens.expires));
      _errors.remove(t.name);
      debugPrint('mcp oauth: ${t.name}: signed in');
    } catch (e) {
      error = _brief(e);
      if (!login.cancelled) _errors[t.name] = 'the last sign-in failed: $error';
      debugPrint('mcp oauth: ${t.name}: sign-in failed: $error');
    } finally {
      await callback.close();
      if (_logins[t.name] == login) _logins.remove(t.name);
    }
    if (!login.cancelled) onLoginDone?.call(t.name, error);
  }

  /// Drops [server]'s sign-in: a waiting one is cancelled, the record deleted, and its tokens
  /// revoked at the authorization server when it can (best effort, after they are deleted here).
  Future<void> forget(String server) async {
    _logins.remove(server)?.cancel();
    _errors.remove(server);
    final r = store.read(server);
    if (r == null) return;
    await store.delete(server);
    final endpoint = r.revocationEndpoint;
    if (endpoint == null) return;
    unawaited(() async {
      for (final (token, hint) in [(r.refreshToken, 'refresh_token'), (r.accessToken, 'access_token')]) {
        if (token == null) continue;
        try {
          final res = await _post(Uri.parse(endpoint), r, {'token': token, 'token_type_hint': hint},
              timeout: const Duration(seconds: 5));
          debugPrint('mcp oauth: $server: $hint revoked (HTTP ${res.statusCode})');
        } catch (e) {
          debugPrint('mcp oauth: $server: could not revoke the $hint at ${Uri.parse(endpoint).origin}');
        }
      }
    }());
  }

  /// Cancels the sign-ins waiting in the browser.
  void cancelAll() {
    for (final l in [..._logins.values]) {
      l.cancel();
    }
    _logins.clear();
  }

  // ---------------------------------------------------------------- discovery

  /// The server's Bearer challenge: an MCP initialize without a token, which a server that wants
  /// a sign-in answers with 401 and `WWW-Authenticate`. Null when it names none.
  Future<OAuthBearerChallengeParameters?> _challenge(String url) async {
    final req = http.Request('POST', Uri.parse(url))
      ..headers.addAll({'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream'})
      ..body = jsonEncode({
        'jsonrpc': '2.0',
        'id': 0,
        'method': 'initialize',
        'params': {
          'protocolVersion': '2025-06-18',
          'capabilities': {},
          'clientInfo': {'name': 'minerva', 'version': '0.1.0'},
        },
      });
    final res = await _http.send(req).timeout(requestTimeout);
    unawaited(res.stream.listen(null, onError: (_) {}).cancel());
    if (res.statusCode != 401 && res.statusCode != 403) {
      throw OAuthException('the server did not ask for a sign-in (HTTP ${res.statusCode})');
    }
    return OAuthBearerChallengeParameters.fromHeader(res.headers['www-authenticate']);
  }

  /// (resource, authorization server issuer, scopes it lists) from the protected resource
  /// metadata: the challenge's `resource_metadata`, else the well-known URLs for the server's path
  /// and its root. A server without any is taken as its own authorization server (the older spec).
  Future<(String, String, String?)> _protectedResource(String url, OAuthBearerChallengeParameters? challenge) async {
    final server = Uri.parse(url).removeFragment();
    final path = server.path == '/' ? '' : server.path;
    final candidates = [
      if (challenge?.resourceMetadata != null) challenge!.resourceMetadata!,
      server.resolve('/.well-known/oauth-protected-resource$path'),
      if (path.isNotEmpty) server.resolve('/.well-known/oauth-protected-resource'),
    ];
    for (final c in candidates) {
      final m = await _getJson(_checkEndpoint(c, 'protected resource metadata URL'));
      if (m == null) continue;
      final servers = m['authorization_servers'];
      if (servers is! List || servers.isEmpty || servers.first is! String) continue;
      final resource = m['resource'] is String ? m['resource'] as String : server.toString();
      if (Uri.tryParse(resource)?.origin != server.origin) {
        throw OAuthException('the server\'s metadata names another resource ($resource)');
      }
      final issuer = _checkEndpoint(Uri.tryParse(servers.first as String), 'authorization server').toString();
      final scopes = m['scopes_supported'];
      return (resource, issuer, scopes is List && scopes.isNotEmpty ? scopes.join(' ') : null);
    }
    return (server.toString(), server.origin, null);
  }

  /// The authorization server's metadata, from the RFC 8414 and OpenID discovery URLs for
  /// [issuer], with its issuer checked and PKCE S256 required.
  Future<_ServerMeta> _authorizationServer(String issuer) async {
    final iss = Uri.parse(issuer);
    final path = iss.path == '/' ? '' : iss.path;
    final candidates = path.isEmpty
        ? [
            iss.resolve('/.well-known/oauth-authorization-server'),
            iss.resolve('/.well-known/openid-configuration'),
          ]
        : [
            iss.resolve('/.well-known/oauth-authorization-server$path'),
            iss.resolve('/.well-known/openid-configuration$path'),
            iss.resolve('$path/.well-known/openid-configuration'),
          ];
    for (final c in candidates) {
      final m = await _getJson(c);
      if (m == null) continue;
      String strip(String s) => s.endsWith('/') ? s.substring(0, s.length - 1) : s;
      if (m['issuer'] is! String || strip(m['issuer'] as String) != strip(issuer)) {
        throw OAuthException('the authorization server\'s metadata names another issuer (${m['issuer']})');
      }
      final methods = m['code_challenge_methods_supported'];
      if (methods is List && !methods.contains('S256')) {
        throw const OAuthException('the authorization server does not support PKCE S256');
      }
      return _ServerMeta(
        issuer: m['issuer'] as String,
        authorizationEndpoint: _checkEndpoint(Uri.tryParse('${m['authorization_endpoint']}'), 'authorization endpoint'),
        tokenEndpoint: _checkEndpoint(Uri.tryParse('${m['token_endpoint']}'), 'token endpoint'),
        registrationEndpoint: m['registration_endpoint'] is String
            ? _checkEndpoint(Uri.tryParse(m['registration_endpoint'] as String), 'registration endpoint')
            : null,
        revocationEndpoint: m['revocation_endpoint'] is String
            ? _checkEndpoint(Uri.tryParse(m['revocation_endpoint'] as String), 'revocation endpoint')
            : null,
        authMethods: (m['token_endpoint_auth_methods_supported'] as List?)?.map((e) => '$e').toList(),
        json: m,
      );
    }
    throw OAuthException('no authorization server metadata found for $issuer');
  }

  /// The client to sign in with: the one from the server's config, a dynamic one registered
  /// before for this server, issuer and redirect URI, or a new dynamic registration. Saved
  /// (without tokens) so a sign-in that is not finished does not register it again.
  Future<OAuthRecord> _client(OAuthTarget t, _ServerMeta meta,
      {required String resource, required String? scope, required String redirectUri}) async {
    OAuthRecord record(String id, String? secret, String method, {bool registered = false}) => OAuthRecord(
          url: t.id,
          issuer: meta.issuer,
          authorizationEndpoint: meta.authorizationEndpoint.toString(),
          tokenEndpoint: meta.tokenEndpoint.toString(),
          revocationEndpoint: meta.revocationEndpoint?.toString(),
          resource: resource,
          scope: scope,
          clientId: id,
          clientSecret: secret,
          authMethod: method,
          redirectUri: registered ? redirectUri : null,
          registered: registered,
        );
    final methods = meta.authMethods;
    if (t.clientId != null) {
      final secret = t.clientSecret;
      final method = secret == null
          ? 'none'
          : (methods == null || methods.contains('client_secret_basic') ? 'client_secret_basic' : 'client_secret_post');
      return record(t.clientId!, secret, method);
    }
    final old = store.read(t.name);
    if (old != null &&
        old.registered &&
        old.url == t.id &&
        old.issuer == meta.issuer &&
        old.redirectUri == redirectUri &&
        old.scope == scope) {
      return record(old.clientId, old.clientSecret, old.authMethod, registered: true);
    }
    final endpoint = meta.registrationEndpoint;
    if (endpoint == null) {
      throw const OAuthException('the authorization server has no dynamic client registration: register an app '
          'there by hand and add the server again with oauth_client_id (and oauth_client_secret)');
    }
    final want = methods == null || methods.contains('none')
        ? 'none'
        : (methods.contains('client_secret_post') ? 'client_secret_post' : 'client_secret_basic');
    final http.Response res;
    try {
      res = await _http
          .post(endpoint,
              headers: {'Content-Type': 'application/json', 'Accept': 'application/json'},
              body: jsonEncode({
                'client_name': 'Minerva',
                'redirect_uris': [redirectUri],
                'grant_types': ['authorization_code', 'refresh_token'],
                'response_types': ['code'],
                'token_endpoint_auth_method': want,
                'application_type': 'native',
                if (scope != null && scope.isNotEmpty) 'scope': scope,
              }))
          .timeout(requestTimeout);
    } catch (e) {
      throw OAuthException('the client registration failed: ${_brief(e)}');
    }
    if (res.statusCode != 200 && res.statusCode != 201) {
      throw OAuthException('the client registration failed: HTTP ${res.statusCode} ${_oauthError(res)}');
    }
    final m = _json(res);
    final id = m?['client_id'];
    if (id is! String || id.isEmpty) throw const OAuthException('the client registration gave no client_id');
    final secret = m!['client_secret'] is String && (m['client_secret'] as String).isNotEmpty ? m['client_secret'] as String : null;
    var method = m['token_endpoint_auth_method'] is String ? m['token_endpoint_auth_method'] as String : want;
    if (method != 'none' && secret == null) method = 'none';
    final r = record(id, secret, method, registered: true);
    await store.write(t.name, r);
    debugPrint('mcp oauth: ${t.name}: registered as a client at ${endpoint.origin}');
    return r;
  }

  // ---------------------------------------------------------------- HTTP

  Future<http.Response> _tokenRequest(OAuthRecord r, Map<String, String> body) =>
      _post(Uri.parse(r.tokenEndpoint), r, body);

  /// A form POST to an OAuth endpoint with the client's authentication.
  Future<http.Response> _post(Uri endpoint, OAuthRecord r, Map<String, String> body, {Duration timeout = requestTimeout}) {
    final headers = {'Accept': 'application/json', 'Content-Type': 'application/x-www-form-urlencoded'};
    final form = {...body};
    switch (r.authMethod) {
      case 'client_secret_basic' when r.clientSecret != null:
        final pair = '${Uri.encodeQueryComponent(r.clientId)}:${Uri.encodeQueryComponent(r.clientSecret!)}';
        headers['Authorization'] = 'Basic ${base64Encode(utf8.encode(pair))}';
      case 'client_secret_post' when r.clientSecret != null:
        form['client_id'] = r.clientId;
        form['client_secret'] = r.clientSecret!;
      default:
        form['client_id'] = r.clientId;
    }
    return _http.post(endpoint, headers: headers, body: form).timeout(timeout);
  }

  ({String access, String? refresh, DateTime? expires}) _parseTokens(http.Response res) {
    final m = _json(res);
    final access = m?['access_token'];
    if (access is! String || access.isEmpty) throw const OAuthException('the token answer has no access_token');
    final type = m!['token_type'];
    if (type is String && type.toLowerCase() != 'bearer') throw OAuthException('unsupported token type $type');
    final expiresIn = m['expires_in'] is num ? (m['expires_in'] as num).toInt() : int.tryParse('${m['expires_in']}');
    final refresh = m['refresh_token'];
    return (
      access: access,
      refresh: refresh is String && refresh.isNotEmpty ? refresh : null,
      expires: expiresIn == null ? null : now().add(Duration(seconds: expiresIn)),
    );
  }

  /// The JSON object of a GET to [url], or null when it is not there (any non-200).
  Future<Map<String, dynamic>?> _getJson(Uri url) async {
    final http.Response res;
    try {
      res = await _http.get(url, headers: {'Accept': 'application/json'}).timeout(requestTimeout);
    } catch (e) {
      throw OAuthException('could not reach ${url.origin}: ${_brief(e)}');
    }
    if (res.statusCode != 200) return null;
    return _json(res);
  }

  static Map<String, dynamic>? _json(http.Response res) {
    if (res.bodyBytes.length > _maxBody) return null;
    try {
      final v = jsonDecode(utf8.decode(res.bodyBytes));
      return v is Map ? v.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  /// An OAuth error answer in a few words (`error` and `error_description`, never the body).
  static String _oauthError(http.Response res) {
    final m = _json(res);
    if (m == null || m['error'] is! String) return '';
    var s = '${m['error']}${m['error_description'] is String ? ': ${m['error_description']}' : ''}';
    if (s.length > 200) s = '${s.substring(0, 200)}…';
    return s;
  }

  static String _brief(Object e) {
    final s = e is OAuthException
        ? e.message
        : e is TimeoutException
            ? 'no answer in time'
            : '$e';
    return s.length > 300 ? '${s.substring(0, 300)}…' : s;
  }

  static bool _isLoopback(String host) => host == '127.0.0.1' || host == 'localhost' || host == '::1' || host == '[::1]';

  /// [u] when it is an absolute HTTPS URL (HTTP only on this machine) without user info or
  /// fragment.
  static Uri _checkEndpoint(Uri? u, String what) {
    if (u == null || !u.hasScheme || u.host.isEmpty || u.userInfo.isNotEmpty || u.hasFragment) {
      throw OAuthException('the server gave no valid $what');
    }
    if (u.scheme != 'https' && !(u.scheme == 'http' && _isLoopback(u.host))) {
      throw OAuthException('the $what is not HTTPS ($u)');
    }
    return u;
  }

  static String _base64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

  static String _random(int bytes) {
    final r = Random.secure();
    return _base64Url(List<int>.generate(bytes, (_) => r.nextInt(256)));
  }

  static Future<void> _openInBrowser(Uri link) async {
    final r = await HostPlatform.openUrl(link);
    if (r.exitCode != 0) throw OAuthException('open failed: ${r.stderr}');
  }
}

class _ServerMeta {
  const _ServerMeta({
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.registrationEndpoint,
    this.revocationEndpoint,
    this.authMethods,
    required this.json,
  });

  final String issuer;
  final Uri authorizationEndpoint;
  final Uri tokenEndpoint;
  final Uri? registrationEndpoint;
  final Uri? revocationEndpoint;
  final List<String>? authMethods;
  final Map<String, dynamic> json;
}

/// The loopback redirect: a listener on 127.0.0.1 that takes the one callback whose `state` is
/// the sign-in's, and answers the browser with a page that says only whether it worked (the code
/// is never repeated in it).
class _Callback {
  _Callback(this._server) {
    _server.listen(_handle, onError: (_) {});
    // A close with nobody waiting any more is not an error of its own.
    _code.future.ignore();
  }

  final HttpServer _server;
  final _code = Completer<String>();
  String? _state;
  String? _issuer;
  bool _issRequired = false;

  Future<String> get code => _code.future;

  String get redirectUri => 'http://127.0.0.1:${_server.port}${McpOAuth.callbackPath}';

  static Future<_Callback> bind(int preferredPort) async {
    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, preferredPort);
    } on SocketException {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    return _Callback(server);
  }

  void expect(String state, {required String issuer, required bool issRequired}) {
    _state = state;
    _issuer = issuer;
    _issRequired = issRequired;
  }

  void fail(Object error) {
    if (!_code.isCompleted) _code.completeError(error);
  }

  Future<void> close() async {
    fail(const OAuthException('closed'));
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    Future<void> page(int status, String title, String text) async {
      res
        ..statusCode = status
        ..headers.contentType = ContentType.html
        ..headers.set('Cache-Control', 'no-store')
        ..headers.set('Referrer-Policy', 'no-referrer')
        ..write('<!doctype html><meta charset="utf-8"><title>Minerva</title>'
            '<body style="font-family:-apple-system,sans-serif;max-width:32em;margin:4em auto;text-align:center">'
            '<h2>${const HtmlEscape().convert(title)}</h2><p>${const HtmlEscape().convert(text)}</p></body>');
      await res.close();
    }

    try {
      if (req.method != 'GET' || req.uri.path != McpOAuth.callbackPath) {
        res.statusCode = HttpStatus.notFound;
        await res.close();
        return;
      }
      final q = req.uri.queryParameters;
      if (_state == null || q['state'] != _state || _code.isCompleted) {
        // Not the sign-in Minerva is waiting for (an old tab, or a forged link): ignored.
        await page(400, 'Unknown sign-in', 'Minerva is not waiting for this sign-in. Start it again from Minerva.');
        return;
      }
      final iss = q['iss'];
      // The page goes out before the sign-in goes on: its end closes this listener.
      if ((iss != null || _issRequired) && iss != _issuer) {
        await page(400, 'Sign-in refused', 'The answer did not come from the expected server.');
        fail(const OAuthException('the answer came from another authorization server'));
        return;
      }
      final error = q['error'];
      if (error != null) {
        final desc = q['error_description'];
        await page(200, 'Sign-in cancelled', 'Minerva did not get access. You can close this tab.');
        fail(OAuthException('the sign-in was refused ($error${desc == null ? '' : ': $desc'})'));
        return;
      }
      final code = q['code'];
      if (code == null || code.isEmpty) {
        await page(400, 'Sign-in failed', 'The answer had no authorization code.');
        fail(const OAuthException('the answer had no authorization code'));
        return;
      }
      await page(200, 'Signed in', 'Minerva has access now. You can close this tab.');
      if (!_code.isCompleted) _code.complete(code);
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }
}
