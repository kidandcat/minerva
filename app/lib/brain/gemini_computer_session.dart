import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';

import '../mcp/display_mcp_server.dart';
import 'brain_session.dart';
import 'fallback.dart';

/// HTTP POST callback used by [GeminiComputerSession] (injectable for tests).
typedef GeminiPostJson = Future<({int status, String body})> Function(
  Uri uri,
  Map<String, String> headers,
  String body,
);

/// A fast, direct Gemini API [BrainSession] for computer-use workers.
///
/// Calls `generativelanguage.googleapis.com` directly over a persistent keep-alive [HttpClient]
/// instead of spawning `agy acp`:
/// - Zero subprocess startup and zero MCP/ACP permission round-trips (calls [handler] in-process).
/// - Screenshots go inline inside `functionResponse.parts` (`inlineData`), eliminating Antigravity's
///   `[Resource offloaded to file://…]` + extra `read_file` LLM turn (~3.8 s saved per screenshot).
/// - Clean, minimal prompt (~1.3k tokens vs ~23.7k tokens with `agy`'s installed skills/tools).
/// - Optional hybrid fast-first mode: runs mechanical turns on `gemini-3.5-flash-lite` (`MINIMAL`
///   thinking, ~0.5–0.8 s/turn) and automatically escalates mid-conversation to `gemini-4-hydrogen`
///   (`LOW`, ~2.0–2.6 s/turn) on any tool error, `zoom` request, repeated call, API error or once
///   [maxFastTurns] is reached, preserving full conversation history and `thoughtSignature`s.
class GeminiComputerSession implements BrainSession {
  GeminiComputerSession({
    required this.apiKey,
    required String model,
    required this.systemPrompt,
    required this.tools,
    required this.handler,
    String? effort,
    this.toJpeg,
    bool? hybrid,
    this.fastModel = defaultFastModel,
    this.replayUserMessages = false,
    this.maxTurns = 40,
    this.maxFastTurns = 10,
    this.maxImagesInContext = 3,
    this.endpoint = defaultEndpoint,
    this.postJson,
    this.requestTimeout = const Duration(seconds: 60),
    this.retryDelay = const Duration(milliseconds: 600),
  })  : model = stripThinkingLevel(model),
        effort = effort ?? levelFromModel(model) {
    this.hybrid = hybrid ?? shouldUseHybrid(this.model, this.effort);
  }

  static const vaultName = 'gemini';
  static const vaultField = 'api_key';
  static const defaultEndpoint = 'https://generativelanguage.googleapis.com';
  static const defaultPrimaryModel = 'gemini-4-hydrogen';
  static const defaultFastModel = 'gemini-3.5-flash-lite';
  static const _contextWindow = 1000000;

  static final _levelSuffix = RegExp(r'-(low|medium|high|xhigh|max)$');

  /// Strips an Antigravity thinking suffix (`gemini-4-hydrogen-low` -> `gemini-4-hydrogen`).
  static String stripThinkingLevel(String model) => model.replaceFirst(_levelSuffix, '');

  /// Extracts the thinking suffix if present (`gemini-4-hydrogen-low` -> `low`).
  static String? levelFromModel(String model) => _levelSuffix.firstMatch(model)?[1];

  /// Whether [model] can run directly on the Gemini Developer API (not Claude/Orchestrator models
  /// served exclusively through Antigravity).
  static bool supportsModel(String model) {
    final base = stripThinkingLevel(model).trim().toLowerCase();
    return base.startsWith('gemini-') && !base.startsWith('gemini-pro-orchestrator');
  }

  /// Hybrid fast-first mode (`gemini-3.5-flash-lite` MINIMAL -> escalate to `gemini-4-hydrogen`
  /// LOW) is used when the user chose the fast Hydrogen-Low profile; explicit higher-effort or
  /// frontier models (`medium`/`high`, Neon, Carbon) run directly on that model.
  static bool shouldUseHybrid(String baseModel, String? effort) {
    final base = stripThinkingLevel(baseModel).toLowerCase();
    if (base == defaultFastModel) return false;
    return base == defaultPrimaryModel && (effort == null || effort == 'low');
  }

  final String apiKey;

  /// Primary Gemini API model id (without thinking suffix), e.g. `gemini-4-hydrogen`.
  String model;

  /// Thinking effort (`low`, `medium`, `high`, `xhigh`), or null for default (`low`).
  String? effort;

  /// Whether to start turns on [fastModel] (`MINIMAL` thinking) and auto-escalate to [model].
  late bool hybrid;

  /// Fast model used before escalation in [hybrid] mode.
  final String fastModel;

  final String systemPrompt;
  final List<McpTool> tools;
  final ToolHandler handler;
  final Future<Uint8List?> Function(Uint8List png)? toJpeg;
  final bool replayUserMessages;
  final int maxTurns;
  final int maxFastTurns;
  final int maxImagesInContext;
  final String endpoint;
  final GeminiPostJson? postJson;
  final Duration requestTimeout;
  final Duration retryDelay;

  final _events = StreamController<BrainEvent>.broadcast();
  @override
  Stream<BrainEvent> get events => _events.stream;

  HttpClient? _client;
  final _contents = <Map<String, Object?>>[];
  final _queued = <String>[];
  final _log = StringBuffer();

  bool _running = false;
  bool _busy = false;
  bool _disposed = false;
  bool _interrupted = false;
  bool _escalated = false;
  int _fastTurnsUsed = 0;
  int _toolSeq = 0;
  String? _lastCallSignature;
  ContextUse? _contextUse;

  /// Whether this session has escalated from [fastModel] to [model].
  bool get escalated => _escalated;

  /// The model that will handle the next request.
  String get activeModel => (hybrid && !_escalated) ? fastModel : model;

  @override
  bool get busy => _busy;

  @override
  bool get running => _running;

  @override
  String get stderrTail => _log.toString();

  @override
  ContextUse? get contextUse => _contextUse;

  @override
  Future<void> start() async {
    if (_disposed) throw StateError('session disposed');
    if (postJson == null && _client == null) {
      _client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        ..idleTimeout = const Duration(seconds: 60);
    }
    _running = true;
  }

  @override
  Future<void> send(String text) async {
    if (_disposed) return;
    if (!_running) await start();
    if (_busy) {
      _queued.add(text);
      if (replayUserMessages) _events.add(MessageTaken());
      return;
    }
    _busy = true;
    _interrupted = false;
    if (replayUserMessages) _events.add(MessageTaken());
    _contents.add({
      'role': 'user',
      'parts': [
        {'text': text},
      ],
    });
    unawaited(_runLoop());
  }

  @override
  void interrupt() {
    if (!_busy) return;
    _interrupted = true;
    // Close active sockets so an in-flight HTTP request aborts promptly.
    _client?.close(force: true);
    _client = null;
  }

  @override
  bool compact() => false;

  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {
    final base = stripThinkingLevel(model);
    if (!supportsModel(base)) return;
    this.model = base;
    this.effort = effort ?? levelFromModel(model);
    hybrid = shouldUseHybrid(this.model, this.effort);
  }

  @override
  void dispose() {
    _disposed = true;
    _interrupted = true;
    _running = false;
    _busy = false;
    _client?.close(force: true);
    _client = null;
    if (!_events.isClosed) _events.close();
  }

  void _addLog(String msg) {
    _log.writeln(msg);
    if (_log.length > 4000) {
      final tail = _log.toString().substring(_log.length - 2000);
      _log
        ..clear()
        ..write(tail);
    }
  }

  // ---------------------------------------------------------------- loop

  Future<void> _runLoop() async {
    try {
      for (var turn = 0; turn < maxTurns; turn++) {
        if (_interrupted || _disposed) {
          _finish(interrupted: true);
          return;
        }
        _pruneOldImages();

        final resp = await _callModelWithFallback();
        if (_interrupted || _disposed) {
          _finish(interrupted: true);
          return;
        }
        if (resp.error != null) {
          _finish(interrupted: false, error: resp.error, limit: resp.limit);
          return;
        }

        final content = resp.content!;
        _contents.add(content);

        final parts = (content['parts'] as List? ?? const []).whereType<Map>().toList();
        final calls = <Map<String, dynamic>>[];
        final textBuf = StringBuffer();
        for (final p in parts) {
          if (p['thought'] == true) continue;
          final fc = p['functionCall'];
          if (fc is Map) {
            calls.add(fc.cast<String, dynamic>());
          } else if (p['text'] is String) {
            textBuf.write(p['text'] as String);
          }
        }

        if (calls.isEmpty) {
          if (_queued.isNotEmpty) {
            final steered = _queued.join('\n\n');
            _queued.clear();
            _contents.add({
              'role': 'user',
              'parts': [
                {'text': steered},
              ],
            });
            continue;
          }
          final reply = textBuf.toString().trim();
          if (reply.isNotEmpty && !_events.isClosed) _events.add(TextDelta(reply));
          _finish(interrupted: false, result: reply);
          return;
        }

        if (activeModel == fastModel) _fastTurnsUsed++;

        final responseParts = <Map<String, Object?>>[];
        var shouldEscalate = false;
        String? escalateReason;
        var yieldedInTurn = false;

        for (final fc in calls) {
          if (_interrupted || _disposed) {
            _finish(interrupted: true);
            return;
          }
          final name = '${fc['name'] ?? ''}';
          final callId = fc['id'] as String?;
          final args = fc['args'] is Map ? (fc['args'] as Map).cast<String, dynamic>() : <String, dynamic>{};

          if (yieldedInTurn) {
            const skipped = ToolResult(
              'Skipped: an earlier action in this turn paused because the user interacted with the screen. '
              'Review the updated screen/ui_tree from that result before continuing.',
              yielded: true,
            );
            responseParts.add(await _functionResponsePart(name, callId, skipped));
            continue;
          }

          final idx = _toolSeq++;
          if (!_events.isClosed) {
            _events.add(ToolStart(idx, name));
            _events.add(ToolInput(idx, name, jsonEncode(args)));
          }

          ToolResult res;
          try {
            res = await handler(name, args);
          } catch (e) {
            res = ToolResult.error('error: $e');
          }

          if (_interrupted || _disposed) {
            _finish(interrupted: true);
            return;
          }

          if (res.yielded) yieldedInTurn = true;

          // Check escalation signals while running on the fast model (skip repeated-call tracking
          // after a user-activity yield so retrying after reviewing the screen does not escalate).
          if (hybrid && !_escalated && activeModel == fastModel && !res.yielded) {
            final sig = '$name:${jsonEncode(args)}';
            if (res.isError) {
              shouldEscalate = true;
              escalateReason = 'tool error on $name';
            } else if (name == 'zoom') {
              shouldEscalate = true;
              escalateReason = 'zoom requested';
            } else if (_lastCallSignature == sig) {
              shouldEscalate = true;
              escalateReason = 'repeated $name call';
            }
            _lastCallSignature = sig;
          }

          responseParts.add(await _functionResponsePart(name, callId, res));
        }

        if (hybrid && !_escalated && _fastTurnsUsed >= maxFastTurns) {
          shouldEscalate = true;
          escalateReason = 'reached $maxFastTurns fast turns';
        }
        if (shouldEscalate && !_escalated) {
          _escalated = true;
          _addLog('gemini_computer: escalated $fastModel -> $model ($escalateReason)');
        }

        // Fold any user steering messages queued while tools ran.
        if (_queued.isNotEmpty) {
          final steered = _queued.join('\n\n');
          _queued.clear();
          responseParts.add({'text': steered});
        }

        _contents.add({'role': 'user', 'parts': responseParts});
      }
      _finish(interrupted: false, error: 'gemini computer use reached max turns ($maxTurns)');
    } catch (e) {
      if (_interrupted || _disposed) {
        _finish(interrupted: true);
      } else {
        _finish(interrupted: false, error: 'gemini computer use failed: $e');
      }
    }
  }

  void _finish({required bool interrupted, String? error, String result = '', ProviderLimit? limit}) {
    _busy = false;
    if (_disposed || _events.isClosed) return;
    _events.add(TurnDone(interrupted: interrupted, error: error, result: result, limit: limit));
  }

  // ---------------------------------------------------------------- API call

  Future<({Map<String, Object?>? content, String? error, ProviderLimit? limit})> _callModelWithFallback() async {
    var result = await _callOnce(activeModel);
    if (_interrupted || _disposed) return (content: null, error: null, limit: null);

    // Transient server errors (500/502/503/504): escalate if on fast model, else 1 quick retry.
    if (result.retryable) {
      if (hybrid && !_escalated && activeModel == fastModel) {
        _escalated = true;
        _addLog('gemini_computer: fast model failed (${result.error}), escalating to $model');
        result = await _callOnce(model);
      } else {
        await Future<void>.delayed(retryDelay);
        if (_interrupted || _disposed) return (content: null, error: null, limit: null);
        result = await _callOnce(activeModel);
      }
    } else if (result.error != null &&
        result.limit == null &&
        hybrid &&
        !_escalated &&
        activeModel == fastModel) {
      // Malformed / empty output or model-specific 400 on fastModel: retry on primary model.
      _escalated = true;
      _addLog('gemini_computer: fast model error (${result.error}), escalating to $model');
      result = await _callOnce(model);
    }

    return (content: result.content, error: result.error, limit: result.limit);
  }

  Future<({Map<String, Object?>? content, String? error, ProviderLimit? limit, bool retryable})> _callOnce(
    String targetModel,
  ) async {
    final uri = Uri.parse('$endpoint/v1beta/models/$targetModel:generateContent');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'x-goog-api-key': apiKey,
    };
    final payload = jsonEncode(_buildRequestBody(targetModel));

    ({int status, String body}) resp;
    try {
      resp = await _post(uri, headers, payload);
    } catch (e) {
      if (_interrupted || _disposed) return (content: null, error: null, limit: null, retryable: false);
      return (content: null, error: 'gemini api network error: $e', limit: null, retryable: true);
    }

    if (resp.status != 200) {
      final msg = _extractApiError(resp.status, resp.body);
      final retryable = resp.status == 500 || resp.status == 502 || resp.status == 503 || resp.status == 504;
      final limit = _limitForStatus(resp.status, msg);
      _addLog('gemini_computer: HTTP ${resp.status} ($targetModel): $msg');
      return (content: null, error: msg, limit: limit, retryable: retryable);
    }

    Map<String, dynamic> decoded;
    try {
      decoded = (jsonDecode(resp.body) as Map).cast<String, dynamic>();
    } catch (e) {
      return (content: null, error: 'gemini api invalid JSON: $e', limit: null, retryable: false);
    }

    final usage = decoded['usageMetadata'];
    if (usage is Map) {
      final tokens = (usage['promptTokenCount'] as num?)?.toInt();
      if (tokens != null && tokens > 0) _contextUse = ContextUse(tokens, _contextWindow);
    }

    final candidates = decoded['candidates'];
    if (candidates is! List || candidates.isEmpty || candidates.first is! Map) {
      return (content: null, error: 'gemini api returned no candidates', limit: null, retryable: false);
    }
    final first = (candidates.first as Map).cast<String, dynamic>();
    final content = first['content'];
    if (content is! Map || (content['parts'] as List? ?? const []).isEmpty) {
      final finish = first['finishReason'];
      return (content: null, error: 'gemini api empty content (finishReason: $finish)', limit: null, retryable: false);
    }

    final cleanContent = <String, Object?>{
      'role': content['role'] ?? 'model',
      'parts': [
        for (final p in content['parts'] as List)
          if (p is Map) p.cast<String, Object?>(),
      ],
    };
    return (content: cleanContent, error: null, limit: null, retryable: false);
  }

  Future<({int status, String body})> _post(Uri uri, Map<String, String> headers, String body) async {
    if (postJson != null) return postJson!(uri, headers, body);
    _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 60);
    final req = await _client!.postUrl(uri).timeout(requestTimeout);
    headers.forEach(req.headers.set);
    req.add(utf8.encode(body));
    final res = await req.close().timeout(requestTimeout);
    final resBody = await res.transform(utf8.decoder).join().timeout(requestTimeout);
    return (status: res.statusCode, body: resBody);
  }

  // ---------------------------------------------------------------- payload helpers

  Map<String, Object?> _buildRequestBody(String targetModel) {
    final thinkingLevel = _thinkingLevelFor(targetModel, effort);
    return {
      'systemInstruction': {
        'parts': [
          {'text': systemPrompt},
        ],
      },
      if (tools.isNotEmpty)
        'tools': [
          {
            'functionDeclarations': [for (final t in tools) toolDeclaration(t)],
          },
        ],
      'contents': _contents,
      'generationConfig': {
        'maxOutputTokens': 2048,
        'mediaResolution': 'MEDIA_RESOLUTION_HIGH',
        if (thinkingLevel != null) 'thinkingConfig': {'thinkingLevel': thinkingLevel},
      },
    };
  }

  static String? _thinkingLevelFor(String targetModel, String? effort) {
    final lower = targetModel.toLowerCase();
    if (lower.contains('flash-lite')) return 'MINIMAL';
    final wanted = (effort ?? 'low').toLowerCase();
    return switch (wanted) {
      'low' => 'LOW',
      'medium' => 'MEDIUM',
      'high' => 'HIGH',
      'xhigh' || 'max' => lower.contains('carbon') ? 'HIGH' : 'XHIGH',
      _ => 'LOW',
    };
  }

  /// Converts an [McpTool] to a Gemini API `functionDeclaration` map.
  @visibleForTesting
  static Map<String, Object?> toolDeclaration(McpTool t) => {
        'name': t.name,
        'description': t.description,
        'parameters': _toGeminiSchema(DisplayMcpServer.portableSchema(t.inputSchema)),
      };

  static Map<String, Object?> _toGeminiSchema(Map<String, dynamic> schema) {
    final out = <String, Object?>{};
    final type = schema['type'];
    if (type is String) out['type'] = type.toUpperCase();
    if (schema['description'] is String) out['description'] = schema['description'];
    if (schema['enum'] is List) out['enum'] = [for (final v in schema['enum'] as List) '$v'];
    if (schema['required'] is List) out['required'] = [for (final v in schema['required'] as List) '$v'];
    if (schema['properties'] is Map) {
      out['properties'] = {
        for (final e in (schema['properties'] as Map).entries)
          '${e.key}': e.value is Map ? _toGeminiSchema((e.value as Map).cast<String, dynamic>()) : e.value,
      };
    }
    if (schema['items'] is Map) {
      out['items'] = _toGeminiSchema((schema['items'] as Map).cast<String, dynamic>());
    }
    return out;
  }

  Future<Map<String, Object?>> _functionResponsePart(String name, String? callId, ToolResult res) async {
    Uint8List? imageBytes = res.jpeg;
    var mime = 'image/jpeg';
    if (imageBytes == null && res.png != null) {
      final converted = toJpeg != null ? await toJpeg!(res.png!) : null;
      if (converted != null) {
        imageBytes = converted;
      } else {
        imageBytes = res.png;
        mime = 'image/png';
      }
    }
    final fr = <String, Object?>{
      'name': name,
      'id': ?callId,
      'response': res.isError ? {'error': res.text} : {'result': res.text},
      if (imageBytes != null)
        'parts': [
          {
            'inlineData': {'mimeType': mime, 'data': base64Encode(imageBytes)},
          },
        ],
    };
    return {'functionResponse': fr};
  }

  /// Keeps only the [maxImagesInContext] most recent screenshots in [_contents] so long
  /// multi-step tasks stay compact and fast (coordinates always refer to the latest screenshot).
  void _pruneOldImages() {
    if (maxImagesInContext <= 0) return;
    final imageHolders = <Map<String, Object?>>[];
    for (final turn in _contents) {
      final parts = turn['parts'];
      if (parts is! List) continue;
      for (final p in parts) {
        if (p is! Map) continue;
        final fr = p['functionResponse'];
        if (fr is Map<String, Object?> && fr['parts'] is List) {
          final fparts = fr['parts'] as List;
          if (fparts.any((fp) => fp is Map && fp['inlineData'] != null)) {
            imageHolders.add(fr);
          }
        }
      }
    }
    final drop = imageHolders.length - maxImagesInContext;
    for (var i = 0; i < drop; i++) {
      imageHolders[i].remove('parts');
    }
  }

  static String _extractApiError(int status, String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] is Map) {
        final e = decoded['error'] as Map;
        final code = e['status'] ?? status;
        final msg = e['message'] ?? body;
        return 'gemini api $code ($status): $msg';
      }
    } catch (_) {}
    final snippet = body.length > 200 ? body.substring(0, 200) : body;
    return 'gemini api HTTP $status: $snippet';
  }

  static ProviderLimit? _limitForStatus(int status, String message) {
    if (status == 401 || status == 403 || message.toLowerCase().contains('api_key_invalid')) {
      return const ProviderLimit(LimitReason.signIn);
    }
    if (status == 429 || message.toLowerCase().contains('resource_exhausted')) {
      return const ProviderLimit(LimitReason.usage);
    }
    return limitIn(message);
  }
}
