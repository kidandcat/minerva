import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// How a webhook's sender signs its requests, so a request is taken only when it really comes
/// from that sender (the URL's key alone is a bearer secret that lives in many places), once
/// (replays are dropped) and fresh.
///
/// Schemes:
///   svix         Svix / Standard Webhooks (Resend, Clerk…): headers svix-id (or webhook-id),
///                svix-timestamp, svix-signature `v1,<base64>`; HMAC-SHA256 of "id.timestamp.body"
///                with the secret (`whsec_<base64>`); the timestamp within [tolerance].
///   hmac-sha256  HMAC-SHA256 of the body with the secret as text, in [header] (default
///                X-Hub-Signature-256, GitHub's), as hex or base64, "sha256=" allowed in front.
///
/// The secret is a vault reference (`name.field`), never the value: the registry is a plain file.
class WebhookSigning {
  const WebhookSigning({required this.scheme, required this.secret, this.header});

  static const schemes = {'svix', 'hmac-sha256'};

  static WebhookSigning? fromJson(Object? j) {
    if (j is! Map) return null;
    final scheme = '${j['scheme'] ?? ''}';
    final secret = '${j['secret'] ?? ''}';
    if (!schemes.contains(scheme) || !secret.contains('.')) return null;
    final header = j['header'];
    return WebhookSigning(scheme: scheme, secret: secret, header: header is String && header.isNotEmpty ? header : null);
  }

  final String scheme;

  /// The vault field with the signing secret: `name.field`.
  final String secret;

  /// hmac-sha256's header.
  final String? header;

  Map<String, dynamic> toJson() => {'scheme': scheme, 'secret': secret, if (header != null) 'header': header};

  @override
  String toString() => '$scheme with {{vault:$secret}}${header == null ? '' : ' in $header'}';
}

/// Checks requests against their webhook's [WebhookSigning], remembering the last messages seen.
class SignatureCheck {
  SignatureCheck({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  /// How old (or how far in the future) a signed timestamp may be.
  static const tolerance = Duration(minutes: 5);

  /// Message ids (or signatures) seen lately, to drop replays.
  final _seen = <String>{};
  static const _remember = 1000;

  static final _hmac = Hmac.sha256();

  /// Whether [ev] carries signature headers for [signing]'s scheme.
  static bool hasSignatureHeaders(Map<String, dynamic> ev, WebhookSigning signing) {
    final h = ev['headers'];
    if (h is! Map) return false;
    final keys = {for (final k in h.keys) '$k'.toLowerCase()};
    return switch (signing.scheme) {
      'svix' => keys.contains('svix-signature') || keys.contains('webhook-signature'),
      'hmac-sha256' => keys.contains((signing.header ?? 'X-Hub-Signature-256').toLowerCase()),
      _ => false,
    };
  }

  /// Null when the request [ev] (as the helper reports it) is signed right with [secret], else
  /// why not. When [recordReplay] is false (dry-run tests), checks replay without recording it.
  Future<String?> verify(
    Map<String, dynamic> ev,
    WebhookSigning signing,
    String secret, {
    bool recordReplay = true,
  }) async {
    final headers = <String, String>{};
    final h = ev['headers'];
    if (h is Map) {
      for (final e in h.entries) {
        final v = e.value;
        headers['${e.key}'.toLowerCase()] = v is List ? v.join(',') : '$v';
      }
    }
    final List<int> body;
    try {
      final raw = '${ev['body'] ?? ''}';
      body = ev['base64'] == true ? base64.decode(raw) : utf8.encode(raw);
    } catch (_) {
      return 'unreadable body';
    }
    return switch (signing.scheme) {
      'svix' => _svix(headers, body, secret, recordReplay: recordReplay),
      'hmac-sha256' =>
        _hmacSha256(headers, body, secret, (signing.header ?? 'X-Hub-Signature-256').toLowerCase(), recordReplay: recordReplay),
      _ => 'unknown signing scheme ${signing.scheme}',
    };
  }

  Future<String?> _svix(
    Map<String, String> headers,
    List<int> body,
    String secret, {
    bool recordReplay = true,
  }) async {
    final id = headers['svix-id'] ?? headers['webhook-id'];
    final ts = headers['svix-timestamp'] ?? headers['webhook-timestamp'];
    final sigs = headers['svix-signature'] ?? headers['webhook-signature'];
    if (id == null || ts == null || sigs == null) return 'not signed (no svix headers)';
    final seconds = int.tryParse(ts);
    if (seconds == null) return 'bad timestamp';
    final age = _now().difference(DateTime.fromMillisecondsSinceEpoch(seconds * 1000)).abs();
    if (age > tolerance) return 'timestamp out of tolerance (${age.inMinutes} min)';
    final List<int> key;
    try {
      key = base64.decode(secret.startsWith('whsec_') ? secret.substring(6) : secret);
    } catch (_) {
      return 'the signing secret is not whsec_<base64>';
    }
    final mac = await _hmac.calculateMac([...utf8.encode('$id.$ts.'), ...body], secretKey: SecretKey(key));
    final want = base64.encode(mac.bytes);
    final ok = sigs.split(' ').any((s) {
      final i = s.indexOf(',');
      return i > 0 && s.substring(0, i) == 'v1' && _same(s.substring(i + 1), want);
    });
    if (!ok) return 'bad signature';
    return _fresh('svix:$id', record: recordReplay);
  }

  Future<String?> _hmacSha256(
    Map<String, String> headers,
    List<int> body,
    String secret,
    String header, {
    bool recordReplay = true,
  }) async {
    var sig = headers[header];
    if (sig == null) return 'not signed (no $header header)';
    if (sig.startsWith('sha256=')) sig = sig.substring(7);
    final mac = await _hmac.calculateMac(body, secretKey: SecretKey(utf8.encode(secret)));
    final hex = mac.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    if (!_same(sig.toLowerCase(), hex) && !_same(sig, base64.encode(mac.bytes))) return 'bad signature';
    return _fresh('hmac:$hex', record: recordReplay);
  }

  /// Null the first time [id] is seen, else that it is a replay.
  String? _fresh(String id, {bool record = true}) {
    if (!record) return _seen.contains(id) ? 'replayed (already received)' : null;
    if (!_seen.add(id)) return 'replayed (already received)';
    while (_seen.length > _remember) {
      _seen.remove(_seen.first);
    }
    return null;
  }

  /// Constant-time comparison.
  static bool _same(String a, String b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return d == 0;
  }
}

/// A token bucket per webhook: [burst] requests at once, then one every [every]. What goes over
/// is kept in the inbox and only counted ([Webhooks] tells the brain in one line).
class WebhookRateLimit {
  WebhookRateLimit({this.burst = 20, this.every = const Duration(seconds: 30), DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final int burst;
  final Duration every;
  final DateTime Function() _now;
  final _buckets = <String, (double, DateTime)>{};

  /// Takes a token for [webhook]: false when it is over the limit.
  bool take(String webhook) {
    final now = _now();
    final (tokens, at) = _buckets[webhook] ?? (burst.toDouble(), now);
    final refilled = (tokens + now.difference(at).inMilliseconds / every.inMilliseconds).clamp(0.0, burst.toDouble());
    if (refilled < 1) {
      _buckets[webhook] = (refilled, now);
      return false;
    }
    _buckets[webhook] = (refilled - 1, now);
    return true;
  }
}
