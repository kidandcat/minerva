import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../app/host_platform.dart';
import '../mcp/display_mcp_server.dart';
import '../store/store.dart';
import '../vault/vault.dart';
import 'brain_session.dart';
import 'fallback.dart';
import 'models.dart';

/// HTTP GET callback used by [OmlxSession.listModels] (injectable for tests).
typedef OmlxGetJson = Future<({int status, String body})> Function(
  Uri uri,
  Map<String, String> headers,
);

/// Streaming HTTP POST callback used by [OmlxSession] (injectable for tests).
///
/// When [status] is not 200, [errorBody] holds the decoded response body and [chunks] may be empty.
typedef OmlxStreamPost = Future<({int status, Stream<String> chunks, String? errorBody})> Function(
  Uri uri,
  Map<String, String> headers,
  String body,
);

/// Connection settings for an OpenAI-compatible oMLX server (`/v1/models`, `/v1/chat/completions`).
class OmlxConfig {
  OmlxConfig({
    required String baseUrl,
    this.apiKey = '',
  }) : baseUrl = normalizeBaseUrl(baseUrl);

  static const vaultName = 'omlx';
  static const vaultApiKeyField = 'api_key';
  static const vaultBaseUrlField = 'base_url';
  static const vaultEndpointField = 'endpoint';
  static const storeBaseUrlKey = 'omlx.base_url';
  static const defaultBaseUrl = 'http://127.0.0.1:8000/v1';

  /// Base URL including `/v1` and without trailing slash (e.g. `http://127.0.0.1:8000/v1`).
  final String baseUrl;

  /// Optional bearer API key (`Authorization: Bearer <apiKey>`).
  final String apiKey;

  Uri get modelsUri => Uri.parse('$baseUrl/models');
  Uri get chatCompletionsUri => Uri.parse('$baseUrl/chat/completions');

  /// Short label for the catalog version field (host and port without credentials or path).
  String get hostLabel {
    final uri = Uri.tryParse(baseUrl);
    if (uri == null || uri.host.isEmpty) return baseUrl;
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  }

  /// Fingerprint used to detect credential/endpoint changes without exposing the secret.
  String get fingerprint => '$baseUrl|${apiKey.length}|${apiKey.hashCode}';

  Map<String, String> authHeaders({bool stream = false}) => {
        if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
        if (stream) 'Content-Type': 'application/json',
        'Accept': stream ? 'text/event-stream' : 'application/json',
      };

  /// Trims whitespace and trailing slashes, appending `/v1` when the URL has no path.
  static String normalizeBaseUrl(String raw) {
    var trimmed = raw.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    if (trimmed.isEmpty) return defaultBaseUrl;
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme && (uri.path.isEmpty || uri.path == '/')) {
      return '$trimmed/v1';
    }
    return trimmed;
  }

  /// Default per-user config file (`~/.config/minerva/omlx.json`).
  static String defaultConfigPath({String? home}) =>
      '${home ?? HostPlatform.homeDir()}${Platform.pathSeparator}.config${Platform.pathSeparator}minerva'
      '${Platform.pathSeparator}omlx.json';

  /// Reads `{base_url|endpoint, api_key}` from [path], or returns null when missing or malformed.
  static OmlxConfig? readConfigFile({String? path}) {
    final file = File(path ?? defaultConfigPath());
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      final url = _nonEmpty(decoded['base_url']) ?? _nonEmpty(decoded['endpoint']);
      final key = _nonEmpty(decoded['api_key']) ?? '';
      if (url == null && key.isEmpty) return null;
      return OmlxConfig(baseUrl: url ?? defaultBaseUrl, apiKey: key);
    } catch (_) {
      return null;
    }
  }

  /// Resolves oMLX settings from [vault], [store], config file (`~/.config/minerva/omlx.json`)
  /// and environment (`OMLX_BASE_URL`, `OMLX_API_KEY`). Returns null when nothing is configured so
  /// Minerva never probes localhost blindly.
  static OmlxConfig? resolve({
    Vault? vault,
    Store? store,
    String? configPath,
    Map<String, String>? env,
  }) {
    final file = readConfigFile(path: configPath);
    final e = env ?? Platform.environment;

    final rawUrl = _nonEmpty(vault?.value(vaultName, vaultBaseUrlField)) ??
        _nonEmpty(vault?.value(vaultName, vaultEndpointField)) ??
        _nonEmpty(store?.get(storeBaseUrlKey)) ??
        _nonEmpty(file?.baseUrl) ??
        _nonEmpty(e['OMLX_BASE_URL']);

    final apiKey = _nonEmpty(vault?.value(vaultName, vaultApiKeyField)) ??
        _nonEmpty(file?.apiKey) ??
        _nonEmpty(e['OMLX_API_KEY']) ??
        '';

    if (rawUrl == null && apiKey.isEmpty) return null;
    return OmlxConfig(baseUrl: rawUrl ?? defaultBaseUrl, apiKey: apiKey);
  }

  static String? _nonEmpty(Object? v) {
    if (v is! String) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }
}

/// Direct OpenAI-compatible [BrainSession] for oMLX servers (`/v1/chat/completions`).
///
/// Supports SSE streaming, tool calling (in-process via [handler] with zero subprocess overhead),
/// `reasoning_content` filtering (Muse Glimmer `to=self` channel), image attachments with
/// context pruning, keepalive frame tolerance, and atomic JSON session persistence.
class OmlxSession implements BrainSession, DetachableSession {
  OmlxSession({
    required this.config,
    required this.model,
    required this.systemPrompt,
    this.tools = const [],
    this.handler,
    this.toJpeg,
    this.sessionId,
    this.forkFromSessionId,
    this.onSessionId,
    this.sessionsDir,
    this.describe = false,
    this.replayUserMessages = false,
    this.maxTurns = 40,
    this.maxImagesInContext = 3,
    this.contextWindow = 32768,
    this.connectTimeout = const Duration(seconds: 15),
    this.chunkTimeout = const Duration(seconds: 120),
    this.retryDelay = const Duration(milliseconds: 600),
    this.streamPost,
    this.getJson,
  });

  final OmlxConfig config;
  String model;
  final String systemPrompt;
  final List<McpTool> tools;
  final ToolHandler? handler;
  final Future<Uint8List?> Function(Uint8List png)? toJpeg;
  String? sessionId;

  /// Optional source session id whose completed history is copied on first start.
  String? forkFromSessionId;
  final void Function(String id)? onSessionId;

  @override
  String? get currentSessionId => sessionId;

  @override
  void disableCrashRetry() {}
  final String? sessionsDir;
  final bool describe;
  final bool replayUserMessages;
  final int maxTurns;
  final int maxImagesInContext;
  final int contextWindow;
  final Duration connectTimeout;
  final Duration chunkTimeout;
  final Duration retryDelay;
  final OmlxStreamPost? streamPost;
  final OmlxGetJson? getJson;

  final _events = StreamController<BrainEvent>.broadcast();
  @override
  Stream<BrainEvent> get events => _events.stream;

  HttpClient? _client;
  final _messages = <Map<String, Object?>>[];
  final _queued = <String>[];
  final _log = StringBuffer();

  bool _running = false;
  bool _busy = false;
  bool _disposed = false;
  bool _interrupted = false;
  int _toolSeq = 0;
  ContextUse? _contextUse;

  @override
  bool get busy => _busy;

  @override
  bool get running => _running;

  @override
  String get stderrTail => _log.toString();

  @override
  ContextUse? get contextUse => _contextUse;

  static String newSessionId() {
    final rng = Random.secure();
    final hex = List<String>.generate(16, (_) => rng.nextInt(16).toRadixString(16)).join();
    return 'omlx-$hex';
  }

  /// Queries `GET <baseUrl>/models` and returns a [ModelCatalog] for oMLX, or null on failure.
  static Future<ModelCatalog?> listModels(
    OmlxConfig config, {
    OmlxGetJson? getJson,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    ({int status, String body}) resp;
    try {
      if (getJson != null) {
        resp = await getJson(config.modelsUri, config.authHeaders()).timeout(timeout);
      } else {
        final client = HttpClient()
          ..connectionTimeout = timeout
          ..idleTimeout = const Duration(seconds: 10);
        try {
          final req = await client.getUrl(config.modelsUri).timeout(timeout);
          config.authHeaders().forEach(req.headers.set);
          final res = await req.close().timeout(timeout);
          final body = await res.transform(utf8.decoder).join().timeout(timeout);
          resp = (status: res.statusCode, body: body);
        } finally {
          client.close(force: true);
        }
      }
    } catch (_) {
      return null;
    }

    if (resp.status != 200) return null;
    try {
      final decoded = jsonDecode(resp.body);
      final data = decoded is Map ? decoded['data'] : null;
      if (data is! List) return null;
      final ids = [
        for (final entry in data)
          if (entry is Map && entry['id'] is String && (entry['id'] as String).trim().isNotEmpty)
            (entry['id'] as String).trim(),
      ];
      if (ids.isEmpty) return null;
      return ModelCatalog.omlx(version: config.hostLabel, models: ids);
    } catch (_) {
      return null;
    }
  }

  /// Converts an [McpTool] to the OpenAI function tool schema.
  @visibleForTesting
  static Map<String, Object?> toolDefinition(McpTool t) => {
        'type': 'function',
        'function': {
          'name': t.name,
          'description': t.description,
          'parameters': DisplayMcpServer.portableSchema(t.inputSchema),
        },
      };

  @override
  Future<void> start() async {
    if (_disposed) throw StateError('session disposed');
    if (sessionId == null || sessionId!.isEmpty) {
      final id = newSessionId();
      sessionId = id;
      onSessionId?.call(id);
    }
    final ownFile = _historyFile;
    if (_messages.isEmpty &&
        forkFromSessionId != null &&
        (ownFile == null || !ownFile.existsSync())) {
      final source = forkFromSessionId!;
      forkFromSessionId = null;
      await _forkHistoryFrom(source);
    } else {
      _loadHistory();
    }
    _running = true;
    if (describe) {
      final catalog = await listModels(config, getJson: getJson);
      if (!_disposed && !_events.isClosed) {
        _events.add(Described({'endpoint': config.baseUrl}, catalog: catalog));
      }
    }
  }

  @override
  Future<void> send(String text) async {
    if (_disposed) return;
    if (!_running) await start();
    if (_busy) {
      _queued.add(text);
      if (replayUserMessages && !_events.isClosed) _events.add(MessageTaken());
      return;
    }
    _busy = true;
    _interrupted = false;
    if (replayUserMessages && !_events.isClosed) _events.add(MessageTaken());
    _messages.add({'role': 'user', 'content': text});
    unawaited(_runLoop());
  }

  @override
  void interrupt() {
    if (!_busy) return;
    _interrupted = true;
    _client?.close(force: true);
    _client = null;
  }

  @override
  bool compact() => false;

  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {
    final trimmed = model.trim();
    if (trimmed.isNotEmpty) this.model = trimmed;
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

        final resp = await _callWithRetry();
        if (_interrupted || _disposed) {
          _finish(interrupted: true);
          return;
        }
        if (resp.error != null) {
          _finish(interrupted: false, error: resp.error, limit: resp.limit);
          return;
        }

        final text = resp.text;
        final calls = resp.toolCalls;

        if (calls.isEmpty) {
          if (text.trim().isEmpty && resp.finishReason == 'length') {
            _finish(
              interrupted: false,
              error: 'oMLX reached max length before producing a reply (reasoning truncated)',
            );
            return;
          }
          _messages.add({'role': 'assistant', 'content': text});
          await _saveHistory();
          if (_queued.isNotEmpty) {
            final steered = _queued.join('\n\n');
            _queued.clear();
            _messages.add({'role': 'user', 'content': steered});
            continue;
          }
          _finish(interrupted: false, result: text.trim());
          return;
        }

        final normalizedCalls = <Map<String, Object?>>[
          for (final tc in calls)
            {
              'id': tc.id,
              'type': 'function',
              'function': {
                'name': tc.name,
                'arguments': _normalizeArgumentsJson(tc.arguments),
              },
            },
        ];
        _messages.add({
          'role': 'assistant',
          'content': text.isEmpty ? null : text,
          'tool_calls': normalizedCalls,
        });

        final imageParts = <Map<String, Object?>>[];
        var yieldedInTurn = false;
        for (final tc in calls) {
          if (_interrupted || _disposed) {
            _finish(interrupted: true);
            return;
          }
          final ToolResult res;
          if (yieldedInTurn) {
            res = const ToolResult(
              'Skipped: an earlier action in this turn paused because the user interacted with the screen. '
              'Review the updated screen/ui_tree from that result before continuing.',
              yielded: true,
            );
          } else {
            res = await _executeToolCall(tc);
            if (res.yielded) yieldedInTurn = true;
          }
          if (_interrupted || _disposed) {
            _finish(interrupted: true);
            return;
          }
          _messages.add({
            'role': 'tool',
            'tool_call_id': tc.id,
            'name': tc.name,
            'content': res.text,
          });
          final imageUrl = await _imageDataUrl(res);
          if (imageUrl != null) {
            imageParts.add({
              'type': 'text',
              'text': 'Image returned by tool ${tc.name}:',
            });
            imageParts.add({
              'type': 'image_url',
              'image_url': {'url': imageUrl},
            });
          }
        }

        if (imageParts.isNotEmpty) {
          if (_queued.isNotEmpty) {
            imageParts.add({'type': 'text', 'text': _queued.join('\n\n')});
            _queued.clear();
          }
          _messages.add({'role': 'user', 'content': imageParts});
        } else if (_queued.isNotEmpty) {
          final steered = _queued.join('\n\n');
          _queued.clear();
          _messages.add({'role': 'user', 'content': steered});
        }
        await _saveHistory();
      }
      _finish(interrupted: false, error: 'oMLX reached max turns ($maxTurns)');
    } catch (e) {
      if (_interrupted || _disposed) {
        _finish(interrupted: true);
      } else {
        _finish(interrupted: false, error: 'oMLX session failed: $e');
      }
    }
  }

  Future<ToolResult> _executeToolCall(_AccumulatedCall tc) async {
    final rawArgs = tc.arguments.trim();
    Map<String, dynamic> args;
    if (rawArgs.isEmpty) {
      args = <String, dynamic>{};
    } else {
      try {
        final decoded = jsonDecode(rawArgs);
        if (decoded is! Map) {
          return ToolResult.error('error: invalid JSON arguments for ${tc.name}: expected a JSON object');
        }
        args = decoded.cast<String, dynamic>();
      } catch (e) {
        return ToolResult.error('error: invalid JSON arguments for ${tc.name}: $e');
      }
    }
    final h = handler;
    if (h == null) return ToolResult.error('error: no tool handler configured for ${tc.name}');
    try {
      return await h(tc.name, args);
    } catch (e) {
      return ToolResult.error('error: $e');
    }
  }

  void _finish({required bool interrupted, String? error, String result = '', ProviderLimit? limit}) {
    _busy = false;
    if (_disposed || _events.isClosed) return;
    _events.add(TurnDone(interrupted: interrupted, error: error, result: result, limit: limit));
  }

  // ---------------------------------------------------------------- HTTP + SSE

  Future<_CallOutcome> _callWithRetry() async {
    var outcome = await _callChatCompletions();
    if (_interrupted || _disposed) return _CallOutcome.empty();
    if (outcome.retryable && !outcome.emittedAnything) {
      await Future<void>.delayed(retryDelay);
      if (_interrupted || _disposed) return _CallOutcome.empty();
      outcome = await _callChatCompletions();
    }
    return outcome;
  }

  Future<_CallOutcome> _callChatCompletions() async {
    final payload = jsonEncode(_buildRequestBody());
    final headers = config.authHeaders(stream: true);
    var emittedAnything = false;

    ({int status, Stream<String> chunks, String? errorBody}) resp;
    try {
      resp = await _postStream(config.chatCompletionsUri, headers, payload);
    } catch (e) {
      if (_interrupted || _disposed) return _CallOutcome.empty();
      return _CallOutcome.error('oMLX network error: $e', retryable: true);
    }

    if (resp.status != 200) {
      final body = resp.errorBody ?? await resp.chunks.join().timeout(connectTimeout, onTimeout: () => '');
      final msg = _extractError(resp.status, body);
      final retryable = resp.status == 502 || resp.status == 503 || resp.status == 504;
      final limit = _limitForStatus(resp.status, msg);
      _addLog('omlx: HTTP ${resp.status} ($model): $msg');
      return _CallOutcome.error(msg, limit: limit, retryable: retryable);
    }

    final textBuf = StringBuffer();
    final callsByIndex = <int, _AccumulatedCall>{};
    final rawNonSse = StringBuffer();
    var sawSseLine = false;
    String? finishReason;
    var pendingLine = '';

    void handleJsonPayload(String jsonStr) {
      Map<String, dynamic> decoded;
      try {
        final parsed = jsonDecode(jsonStr);
        if (parsed is! Map) return;
        decoded = parsed.cast<String, dynamic>();
      } catch (e) {
        _addLog('omlx: skipped invalid SSE JSON chunk: $e');
        return;
      }

      if (decoded['error'] != null) {
        throw _OmlxStreamException(_extractError(500, jsonStr));
      }

      final usage = decoded['usage'];
      if (usage is Map) {
        final promptTokens = (usage['prompt_tokens'] as num?)?.toInt();
        if (promptTokens != null && promptTokens > 0) {
          _contextUse = ContextUse(promptTokens, contextWindow);
        }
      }

      final choices = decoded['choices'];
      if (choices is! List || choices.isEmpty) return;
      final first = choices.first;
      if (first is! Map) return;

      final fr = first['finish_reason'];
      if (fr is String && fr.isNotEmpty) finishReason = fr;

      // Support both SSE `delta` and non-streaming `message` shapes.
      final delta = first['delta'] is Map
          ? (first['delta'] as Map).cast<String, dynamic>()
          : (first['message'] is Map ? (first['message'] as Map).cast<String, dynamic>() : null);
      if (delta == null) return;

      // Intentionally ignore `reasoning_content` / `reasoning` (Muse Glimmer's `to=self` channel).
      final content = delta['content'];
      if (content is String && content.isNotEmpty) {
        textBuf.write(content);
        emittedAnything = true;
        if (!_disposed && !_events.isClosed) _events.add(TextDelta(content));
      }

      final tcList = delta['tool_calls'];
      if (tcList is List) {
        for (var pos = 0; pos < tcList.length; pos++) {
          final item = tcList[pos];
          if (item is! Map) continue;
          final idx = (item['index'] as num?)?.toInt() ?? pos;
          final acc = callsByIndex.putIfAbsent(idx, () => _AccumulatedCall(id: 'call_${_toolSeq}_$idx'));

          final rawId = item['id'];
          if (rawId is String && rawId.isNotEmpty) acc.id = rawId;

          final fn = item['function'];
          if (fn is Map) {
            final namePart = fn['name'];
            if (namePart is String && namePart.isNotEmpty) {
              acc.name += namePart;
              if (!acc.started && acc.name.isNotEmpty) {
                acc.started = true;
                acc.seq = _toolSeq++;
                emittedAnything = true;
                if (!_disposed && !_events.isClosed) _events.add(ToolStart(acc.seq, acc.name));
              }
            }
            final argPart = fn['arguments'];
            if (argPart is String && argPart.isNotEmpty) {
              acc.arguments += argPart;
              if (acc.started) {
                emittedAnything = true;
                if (!_disposed && !_events.isClosed) {
                  _events.add(ToolInput(acc.seq, acc.name, acc.arguments));
                }
              }
            } else if (argPart is Map) {
              acc.arguments = jsonEncode(argPart);
              if (acc.started) {
                emittedAnything = true;
                if (!_disposed && !_events.isClosed) {
                  _events.add(ToolInput(acc.seq, acc.name, acc.arguments));
                }
              }
            }
          }
        }
      }
    }

    void processLine(String rawLine) {
      final line = rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;
      if (line.isEmpty || line.startsWith(':')) return;
      if (line.startsWith('data:')) {
        sawSseLine = true;
        final data = line.substring(5).trim();
        if (data.isEmpty || data == '[DONE]') return;
        handleJsonPayload(data);
        return;
      }
      if (!sawSseLine) {
        rawNonSse.writeln(line);
      }
    }

    try {
      final it = StreamIterator<String>(resp.chunks);
      try {
        while (true) {
          final hasNext = await it.moveNext().timeout(chunkTimeout);
          if (!hasNext) break;
          if (_interrupted || _disposed) return _CallOutcome.empty();
          pendingLine += it.current;
          while (true) {
            final nl = pendingLine.indexOf('\n');
            if (nl < 0) break;
            final line = pendingLine.substring(0, nl);
            pendingLine = pendingLine.substring(nl + 1);
            processLine(line);
          }
        }
      } finally {
        await it.cancel();
      }
      if (pendingLine.isNotEmpty) processLine(pendingLine);
      if (!sawSseLine && rawNonSse.isNotEmpty) {
        handleJsonPayload(rawNonSse.toString().trim());
      }
    } on _OmlxStreamException catch (e) {
      final limit = limitIn(e.message);
      _addLog('omlx: stream error ($model): ${e.message}');
      return _CallOutcome.error(e.message, limit: limit, emittedAnything: emittedAnything);
    } on TimeoutException {
      if (_interrupted || _disposed) return _CallOutcome.empty();
      return _CallOutcome.error(
        'oMLX timed out waiting for stream data (${chunkTimeout.inSeconds}s)',
        emittedAnything: emittedAnything,
        retryable: !emittedAnything,
      );
    } catch (e) {
      if (_interrupted || _disposed) return _CallOutcome.empty();
      return _CallOutcome.error(
        'oMLX stream error: $e',
        emittedAnything: emittedAnything,
        retryable: !emittedAnything,
      );
    }

    final orderedKeys = callsByIndex.keys.toList()..sort();
    final calls = [
      for (final k in orderedKeys)
        if (callsByIndex[k]!.name.isNotEmpty) callsByIndex[k]!,
    ];
    for (final c in calls) {
      if (!c.started) {
        c.started = true;
        c.seq = _toolSeq++;
        if (!_disposed && !_events.isClosed) {
          _events.add(ToolStart(c.seq, c.name));
          if (c.arguments.isNotEmpty) _events.add(ToolInput(c.seq, c.name, c.arguments));
        }
      }
    }
    return _CallOutcome(
      text: textBuf.toString(),
      toolCalls: calls,
      finishReason: finishReason,
      emittedAnything: emittedAnything,
    );
  }

  Future<({int status, Stream<String> chunks, String? errorBody})> _postStream(
    Uri uri,
    Map<String, String> headers,
    String body,
  ) async {
    if (streamPost != null) return streamPost!(uri, headers, body);
    final client = _client ??= HttpClient()
      ..connectionTimeout = connectTimeout
      ..idleTimeout = const Duration(seconds: 60);
    final req = await client.postUrl(uri).timeout(connectTimeout);
    headers.forEach(req.headers.set);
    req.add(utf8.encode(body));
    final res = await req.close().timeout(chunkTimeout);
    if (res.statusCode != 200) {
      final errBody = await res.transform(utf8.decoder).join().timeout(connectTimeout, onTimeout: () => '');
      return (status: res.statusCode, chunks: const Stream<String>.empty(), errorBody: errBody);
    }
    return (status: res.statusCode, chunks: res.transform(utf8.decoder), errorBody: null);
  }

  Map<String, Object?> _buildRequestBody() => {
        'model': model,
        'messages': [
          if (systemPrompt.trim().isNotEmpty) {'role': 'system', 'content': systemPrompt},
          ..._messages,
        ],
        'stream': true,
        'stream_options': {'include_usage': true},
        if (tools.isNotEmpty) 'tools': [for (final t in tools) toolDefinition(t)],
        if (tools.isNotEmpty) 'tool_choice': 'auto',
      };

  // ---------------------------------------------------------------- images & history

  Future<String?> _imageDataUrl(ToolResult res) async {
    Uint8List? bytes = res.jpeg;
    var mime = 'image/jpeg';
    if (bytes == null && res.png != null) {
      final converted = toJpeg != null ? await toJpeg!(res.png!) : null;
      if (converted != null && converted.length < res.png!.length) {
        bytes = converted;
      } else {
        bytes = res.png;
        mime = 'image/png';
      }
    }
    if (bytes == null) return null;
    return 'data:$mime;base64,${base64Encode(bytes)}';
  }

  /// Keeps only the [maxImagesInContext] most recent image attachments in [_messages].
  void _pruneOldImages() {
    if (maxImagesInContext <= 0) return;
    final holders = <List<Object?>>[];
    for (final msg in _messages) {
      if (msg['role'] != 'user') continue;
      final content = msg['content'];
      if (content is! List) continue;
      for (final part in content) {
        if (part is Map && part['type'] == 'image_url') {
          holders.add(content);
          break;
        }
      }
    }
    final drop = holders.length - maxImagesInContext;
    for (var i = 0; i < drop; i++) {
      holders[i].removeWhere((p) => p is Map && p['type'] == 'image_url');
      holders[i].add({'type': 'text', 'text': '[earlier image omitted to save context]'});
    }
  }

  File? _historyFileFor(String? id) {
    final dir = sessionsDir;
    if (dir == null || id == null || id.isEmpty) return null;
    final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
    return File('$dir${Platform.pathSeparator}$safe.json');
  }

  File? get _historyFile => _historyFileFor(sessionId);

  Future<void> _forkHistoryFrom(String sourceId) async {
    final f = _historyFileFor(sourceId);
    if (f == null || !f.existsSync()) return;
    try {
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is! List) return;
      for (final entry in decoded) {
        if (entry is! Map) continue;
        final m = entry.cast<String, Object?>();
        if (m['role'] == 'system') continue;
        _messages.add(m);
      }
      // Drop any trailing incomplete turn or unresolved tool_calls so the forked transcript stays valid.
      while (_messages.isNotEmpty) {
        final last = _messages.last;
        final hasCalls = last['tool_calls'] is List && (last['tool_calls'] as List).isNotEmpty;
        if (last['role'] == 'assistant' && !hasCalls) break;
        _messages.removeLast();
      }
      await _saveHistory();
    } catch (e) {
      _messages.clear();
      _addLog('omlx: could not fork session history from $sourceId: $e');
    }
  }

  void _loadHistory() {
    if (_messages.isNotEmpty) return;
    final f = _historyFile;
    if (f == null || !f.existsSync()) return;
    try {
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is! List) return;
      for (final entry in decoded) {
        if (entry is! Map) continue;
        final m = entry.cast<String, Object?>();
        if (m['role'] == 'system') continue;
        _messages.add(m);
      }
    } catch (e) {
      _addLog('omlx: could not load session history: $e');
    }
  }

  Future<void> _saveHistory() async {
    final f = _historyFile;
    if (f == null) return;
    try {
      final parent = f.parent;
      if (!parent.existsSync()) await parent.create(recursive: true);
      await HostPlatform.chmodStrict('700', parent.path, onError: (e) => FileSystemException(e, parent.path));
      final tmp = File('${f.path}.tmp-${DateTime.now().microsecondsSinceEpoch}');
      await tmp.writeAsString('', flush: true);
      await HostPlatform.chmodStrict('600', tmp.path, onError: (e) => FileSystemException(e, tmp.path));
      await tmp.writeAsString(jsonEncode(_messages), flush: true);
      await tmp.rename(f.path);
    } catch (e) {
      _addLog('omlx: could not save session history: $e');
    }
  }

  /// Ensures `assistant.tool_calls[].function.arguments` is always a valid JSON object string,
  /// required by chat templates (such as Muse Glimmer's Jinja template) that deserialize arguments.
  static String _normalizeArgumentsJson(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return '{}';
    try {
      final decoded = jsonDecode(t);
      if (decoded is Map) return jsonEncode(decoded);
    } catch (_) {}
    return '{}';
  }

  static String _extractError(int status, String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is Map && err['message'] != null) {
          return 'oMLX API ($status): ${err['message']}';
        }
        if (err is String && err.isNotEmpty) {
          return 'oMLX API ($status): $err';
        }
        if (decoded['detail'] != null) {
          return 'oMLX API ($status): ${decoded['detail']}';
        }
      }
    } catch (_) {}
    final trimmed = body.trim();
    final snippet = trimmed.length > 240 ? trimmed.substring(0, 240) : trimmed;
    return snippet.isEmpty ? 'oMLX API HTTP $status' : 'oMLX API HTTP $status: $snippet';
  }

  static ProviderLimit? _limitForStatus(int status, String message) {
    if (status == 401 || status == 403) return const ProviderLimit(LimitReason.signIn);
    if (status == 429) return const ProviderLimit(LimitReason.usage);
    return limitIn(message);
  }
}

class _AccumulatedCall {
  _AccumulatedCall({required this.id});

  String id;
  String name = '';
  String arguments = '';
  bool started = false;
  int seq = -1;
}

class _CallOutcome {
  const _CallOutcome({
    this.text = '',
    this.toolCalls = const [],
    this.finishReason,
    this.error,
    this.limit,
    this.retryable = false,
    this.emittedAnything = false,
  });

  factory _CallOutcome.empty() => const _CallOutcome();

  factory _CallOutcome.error(
    String error, {
    ProviderLimit? limit,
    bool retryable = false,
    bool emittedAnything = false,
  }) =>
      _CallOutcome(error: error, limit: limit, retryable: retryable, emittedAnything: emittedAnything);

  final String text;
  final List<_AccumulatedCall> toolCalls;
  final String? finishReason;
  final String? error;
  final ProviderLimit? limit;
  final bool retryable;
  final bool emittedAnything;
}

class _OmlxStreamException implements Exception {
  const _OmlxStreamException(this.message);
  final String message;

  @override
  String toString() => message;
}
