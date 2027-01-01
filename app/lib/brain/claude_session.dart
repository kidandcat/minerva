import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../app/host_platform.dart';
import 'brain_session.dart';
import 'fallback.dart';
import 'models.dart';

/// A long-lived headless Claude Code process (stream-json in/out), kept warm between turns.
///
/// The conversation is saved by Claude Code under [sessionId] and resumed on the next start, so
/// it survives restarts; Claude Code compacts it on its own when it reaches [autocompact] tokens,
/// and on request between turns ([compact]).
class ClaudeSession implements BrainSession, ProcessBackedSession, DetachableSession {
  ClaudeSession({
    required this.model,
    required this.systemPrompt,
    required this.mcpUrl,
    required this.workDir,
    required this.sessionId,
    this.forkFromSessionId,
    this.onSessionId,
    this.allowCrashRetry = true,
    this.effort = 'low',
    this.fast = false,
    this.describe = false,
    this.builtinTools = const ['WebSearch', 'WebFetch'],
    this.toolSearch = false,
    this.autocompact = '100k',
    this.replayUserMessages = false,
  });

  /// Claude Code model (an alias such as `opus` or a full id), effort level (null: the
  /// model has none) and fast mode. Change them with [reconfigure].
  String model;
  String? effort;
  bool fast;

  final String systemPrompt;
  final String mcpUrl;
  final String workDir;

  /// Ask Claude Code, at every start, for its version and models (a [Described] event).
  final bool describe;

  /// Claude Code session id (a UUID). Resumed when Claude Code already has it on disk.
  String sessionId;

  /// Optional source session id to fork from on first start (`--resume <fork> --fork-session`).
  /// Cleared once the forked session initializes or exists on disk.
  String? forkFromSessionId;

  /// Called if Claude Code reports a different session id in `system/init`.
  final void Function(String id)? onSessionId;

  /// Whether a mid-turn process crash restarts and replays the in-flight prompt once.
  bool allowCrashRetry;

  @override
  String? get currentSessionId => sessionId;

  @override
  void disableCrashRetry() => allowCrashRetry = false;

  /// Claude Code built-in tools to allow, besides Minerva's MCP tools.
  final List<String> builtinTools;

  /// Load MCP tools without `anthropic/alwaysLoad` on demand, through Claude Code's tool search:
  /// the model sees only their names until it searches for one (design §3.1.4).
  final bool toolSearch;

  /// Context size that triggers Claude Code's auto-compaction (kept low: a smaller context
  /// answers faster, and voice latency matters more than recall; search_history covers the rest).
  final String autocompact;

  /// Emit [MessageTaken] for each sent message as Claude Code consumes it. A message sent while
  /// a turn runs may be folded into that turn instead of getting its own, so counting turns
  /// does not tell when all sent messages were answered.
  final bool replayUserMessages;

  static const displayServer = 'minerva';
  static const _prefix = 'mcp__${displayServer}__';

  final _events = StreamController<BrainEvent>.broadcast();
  @override
  Stream<BrainEvent> get events => _events.stream;

  Process? _proc;
  @override
  int? get processPid => _proc?.pid;
  @override
  bool busy = false;
  bool _discard = false;
  Future<void>? _starting;

  /// [reconfigure] waits for the turn in progress to end.
  bool _restartPending = false;

  /// The message of the turn in progress, and whether it was already re-sent after a crash.
  String? _inFlight;
  bool _retried = false;

  /// The reset of a usage limit Claude Code said this turn hit (`DateTime(0)`: it did not say when).
  DateTime? _limitResets;
  final _toolNames = <int, String>{};
  final _toolJson = <int, StringBuffer>{};
  final _log = StringBuffer();

  /// A compaction asked for with [compact] is running; [_held]: messages sent meanwhile, written
  /// once it has been canceled. What it said so far: why it failed and the tokens before and after.
  bool _compacting = false;
  final _held = <String>[];
  String? _compactError;
  int? _compactBefore;
  int? _compactAfter;

  /// The context at the latest model call (tokens and model) and the window from a turn's result.
  int? _contextTokens;
  String? _contextModel;
  int? _contextWindow;

  /// Tests only: takes what would go to Claude Code's stdin, as if its process were running.
  void Function(Map<String, Object?> msg)? debugWrite;

  bool get _attached => _proc != null || debugWrite != null;

  @override
  String get stderrTail => _log.toString();

  /// Writes the MCP config to a file only the user can read (a fresh mkdtemp directory, 0700, and
  /// the file 0600), for `--mcp-config`; removed when the process exits.
  static Future<String> _writeMcpConfig(String json) async {
    final dir = await Directory.systemTemp.createTemp('minerva-mcp-');
    await HostPlatform.restrictDirs([dir.path]);
    final f = File('${dir.path}/mcp.json');
    await f.writeAsString('');
    await HostPlatform.restrictFile(f.path);
    await f.writeAsString(json, flush: true);
    return f.path;
  }

  static void _removeMcpConfig(String path) {
    try {
      File(path).parent.deleteSync(recursive: true);
    } catch (_) {}
  }

  /// Starts Claude Code, resuming [sessionId] if it exists. Concurrent calls share one start.
  @override
  Future<void> start() => _starting ??= _start().whenComplete(() => _starting = null);

  Future<void> _start() async {
    final env = await loginEnvironment();
    // With tool search Claude Code stops waiting for MCP servers before the first turn, which
    // could then start without Minerva's upfront tools.
    if (toolSearch) env['MCP_CONNECTION_NONBLOCKING'] = '0';
    // Commands and worker-launched computer_use can run for minutes (matches Codex's tool_timeout_sec).
    env.putIfAbsent('MCP_TOOL_TIMEOUT', () => '900000');
    final claude = findExecutable('claude', HostPlatform.pathValue(env));
    if (claude == null) throw StateError('`claude` not found. Install Claude Code and sign in first.');
    await Directory(workDir).create(recursive: true);
    // In a private file, not on the command line: `ps` shows every process's arguments to every
    // local user, and the URL's secret path is all it takes to call Minerva's tools.
    final mcpConfig = await _writeMcpConfig(jsonEncode({
      'mcpServers': {
        displayServer: {'type': 'http', 'url': mcpUrl},
      },
    }));
    final builtins = [...builtinTools, if (toolSearch) 'ToolSearch'];
    final args = [
      '-p',
      '--input-format', 'stream-json',
      '--output-format', 'stream-json',
      '--include-partial-messages',
      '--verbose',
      if (replayUserMessages) '--replay-user-messages',
      '--append-system-prompt', systemPrompt,
      '--mcp-config', mcpConfig,
      '--strict-mcp-config',
      // Built-in tools: only the ones given. Minerva's tools come from our MCP server.
      '--tools', builtins.join(','),
      '--allowedTools', ['mcp__$displayServer', ...builtins].join(','),
      '--setting-sources', '',
      ...buildSessionArgs(),
      '--autocompact', autocompact,
      if (effort != null) ...['--effort', effort!],
      // Fast mode is opt-in for headless sessions; the account may still refuse it (see
      // [Described]).
      if (fast) ...['--settings', jsonEncode({'fastMode': true})],
      '--model', model,
    ];
    final p = await HostPlatform.startIsolated(claude, args, workingDirectory: workDir, environment: env,
        includeParentEnvironment: false, runInShell: HostPlatform.needsShell(claude));
    _proc = p;
    p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
    p.stderr.transform(utf8.decoder).listen((s) {
      _log.write(s);
      if (_log.length > 4000) {
        final tail = _log.toString().substring(_log.length - 2000);
        _log
          ..clear()
          ..write(tail);
      }
    });
    unawaited(p.exitCode.then((code) {
      _removeMcpConfig(mcpConfig);
      if (_proc != p) return;
      _proc = null;
      if (_compacting) {
        // Held messages: the one in flight is sent again below.
        _held.clear();
        _restartPending = false; // the next start takes the new settings anyway
        _compactError = 'claude exited ($code)';
        _compactionEnded();
      }
      if (!busy) return;
      final pending = _inFlight;
      if (pending != null && allowCrashRetry && !_retried && !_discard) {
        // The process died mid-turn (killed, crashed): restart it, resuming the same
        // conversation, and send the turn again once before reporting an error.
        _retried = true;
        busy = false;
        unawaited(send(pending).catchError((Object e) {
          busy = false;
          _events.add(TurnDone(interrupted: false, error: 'claude restart failed: $e'));
        }));
        return;
      }
      busy = false;
      _inFlight = null;
      _retried = false;
      _events.add(TurnDone(interrupted: _discard, error: _discard ? null : 'claude exited ($code): ${stderrTail.trim()}'));
    }));
    if (describe) {
      _write({
        'type': 'control_request',
        'request_id': 'describe',
        'request': {'subtype': 'initialize'},
      });
    }
  }

  /// Switches the model, effort or fast mode. A running process is restarted on the same
  /// conversation ([sessionId] is resumed), at once when idle, else when the turn ends.
  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {
    if (model == this.model && effort == this.effort && fast == this.fast) return;
    this.model = model;
    this.effort = effort;
    this.fast = fast;
    if (_proc == null && _starting == null) return;
    if (busy || _compacting) {
      _restartPending = true;
    } else {
      _restart();
    }
  }

  void _restart() {
    _restartPending = false;
    final p = _proc;
    _proc = null; // its exit is then not taken for a crash
    p?.kill();
    unawaited(start().catchError((Object e) => _log.write('claude restart failed: $e\n')));
  }

  @override
  bool get running => _proc != null;

  @override
  Future<void> send(String text) async {
    if (_starting != null) await _starting;
    if (!_attached) await start();
    // An interrupted turn closes within a few ms; wait for it so turns don't overlap.
    for (var i = 0; i < 100 && busy; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    busy = true;
    _discard = false;
    _inFlight = text;
    if (_compacting) {
      // A turn does not wait for a compaction: it is canceled (back in a moment) and the
      // message goes right after it.
      if (_held.isEmpty) _interrupt();
      _held.add(text);
      return;
    }
    _writeUser(text);
  }

  void _writeUser(String text) => _write({
    'type': 'user',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  });

  @override
  void interrupt() {
    if (!busy || !_attached) return;
    if (_held.isNotEmpty) {
      // Not sent yet (the canceled compaction is still ending): it is dropped.
      _held.clear();
      busy = false;
      _inFlight = null;
      _retried = false;
      _events.add(TurnDone(interrupted: true));
      return;
    }
    _discard = true;
    _interrupt();
  }

  void _interrupt() => _write({
    'type': 'control_request',
    'request_id': 'int-${DateTime.now().microsecondsSinceEpoch}',
    'request': {'subtype': 'interrupt'},
  });

  @override
  ContextUse? get contextUse {
    final tokens = _contextTokens;
    final window = _contextWindow;
    if (tokens == null || window == null) return null;
    // Claude Code compacts on its own at [autocompact]: that is the window it really has.
    final limit = autocompactTokens(autocompact);
    return ContextUse(tokens, limit == null ? window : min(window, limit));
  }

  /// Sends Claude Code's `/compact` (it answers it itself, with a `result` of its own).
  @override
  bool compact() {
    if (busy || _compacting || _starting != null || !_attached) return false;
    _compacting = true;
    _compactError = null;
    _compactBefore = null;
    _compactAfter = null;
    _writeUser('/compact');
    return true;
  }

  void _compactionEnded() {
    _compacting = false;
    final ok = _compactError == null && _compactAfter != null;
    _events.add(Compacted(
        ok: ok, before: _compactBefore, after: _compactAfter, error: ok ? null : _compactError ?? 'not compacted'));
    if (_held.isNotEmpty) {
      final held = [..._held];
      _held.clear();
      held.forEach(_writeUser);
    } else if (_restartPending) {
      _restart();
    }
  }

  @override
  void dispose() {
    HostPlatform.stopProcess(_proc);
    _proc = null;
  }

  void _write(Map<String, Object?> msg) {
    final w = debugWrite;
    if (w != null) return w(msg);
    _proc?.stdin.writeln(jsonEncode(msg));
  }

  /// A line of Claude Code's stream-json output (public for tests: a turn's lines without a process).
  void onLine(String line) {
    Map<String, dynamic> ev;
    try {
      ev = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (ev['type']) {
      case 'system' when ev['subtype'] == 'init':
        forkFromSessionId = null;
        final reported = ev['session_id'];
        if (reported is String && reported.isNotEmpty && reported != sessionId) {
          sessionId = reported;
          onSessionId?.call(reported);
        }
      case 'system' when ev['subtype'] == 'status':
        _events.add(Compacting(ev['status'] == 'compacting'));
        if (_compacting && ev['compact_result'] != null) {
          _compactError = ev['compact_result'] == 'success' ? null : '${ev['compact_error'] ?? ev['compact_result']}';
        }
      case 'system' when ev['subtype'] == 'compact_boundary':
        final meta = ev['compact_metadata'];
        if (_compacting && meta is Map) {
          _compactBefore = (meta['pre_tokens'] as num?)?.toInt();
          _compactAfter = (meta['post_tokens'] as num?)?.toInt();
        }
        // Known again at the next model call.
        _contextTokens = null;
      case 'assistant' when ev['parent_tool_use_id'] == null:
        final message = ev['message'];
        if (message is! Map || message['model'] == '<synthetic>' || message['usage'] is! Map) return;
        final tokens = contextTokens(message['usage'] as Map);
        if (tokens > 0) {
          _contextTokens = tokens;
          _contextModel = message['model'] as String?;
        }
      case 'user' when replayUserMessages && _hasText(ev):
        _events.add(MessageTaken());
      case 'stream_event':
        if (_discard) return;
        final e = ev['event'] as Map<String, dynamic>;
        final index = (e['index'] as int?) ?? 0;
        switch (e['type']) {
          case 'content_block_start':
            final block = e['content_block'] as Map<String, dynamic>;
            if (block['type'] == 'tool_use' || block['type'] == 'server_tool_use') {
              final name = _shortName(block['name'] as String);
              _toolNames[index] = name;
              _toolJson[index] = StringBuffer();
              _events.add(ToolStart(index, name));
            }
          case 'content_block_delta':
            final d = e['delta'] as Map<String, dynamic>;
            if (d['type'] == 'text_delta') {
              _events.add(TextDelta(d['text'] as String));
            } else if (d['type'] == 'input_json_delta' && _toolJson.containsKey(index)) {
              _toolJson[index]!.write(d['partial_json'] as String);
              _events.add(ToolInput(index, _toolNames[index]!, _toolJson[index].toString()));
            }
        }
      case 'rate_limit_event':
        // Claude Code says how the account's limits stand; "rejected" means this turn hit one.
        final info = ev['rate_limit_info'];
        if (info is! Map) return;
        final resets = info['resetsAt'];
        _limitResets = info['status'] == 'rejected'
            ? (resets is num ? DateTime.fromMillisecondsSinceEpoch(resets.toInt() * 1000) : DateTime(0))
            : null;
      case 'result' when _compacting && ev['local_command'] == 'compact':
        _compactionEnded();
      case 'result':
        final window = contextWindowOf(ev['modelUsage'], _contextModel);
        if (window != null) _contextWindow = window;
        busy = false;
        _inFlight = null;
        _retried = false;
        _toolNames.clear();
        _toolJson.clear();
        final interrupted = _discard || ev['subtype'] == 'error_during_execution';
        _discard = false;
        final isError = ev['is_error'] == true && !interrupted;
        final resets = _limitResets;
        _limitResets = null;
        _events.add(TurnDone(
          interrupted: interrupted,
          error: isError ? '${ev['result'] ?? ev['subtype']}' : null,
          result: ev['result'] is String ? ev['result'] as String : '',
          limit: isError && resets != null
              ? ProviderLimit(LimitReason.usage, resetsAt: resets.year == 0 ? null : resets)
              : null,
        ));
        if (fast && ev['fast_mode_state'] is String) {
          _events.add(FastModeState(
              on: ev['fast_mode_state'] == 'on', reason: ev['fast_mode_disabled_reason'] as String?));
        }
        if (_restartPending) _restart();
      case 'control_response':
        final r = ev['response'];
        if (r is Map && r['request_id'] == 'describe' && r['subtype'] == 'success' && r['response'] is Map) {
          final info = (r['response'] as Map).cast<String, dynamic>();
          _events.add(Described(info, catalog: ModelCatalog.fromInfo(info)));
        }
    }
  }

  /// The context a model call had: its input (new, cached and written to the cache) and output.
  static int contextTokens(Map usage) => [
    'input_tokens',
    'cache_creation_input_tokens',
    'cache_read_input_tokens',
    'output_tokens',
  ].fold(0, (sum, k) => sum + ((usage[k] as num?)?.toInt() ?? 0));

  /// The context window of [model] in a result's `modelUsage` (else the largest there), or null.
  static int? contextWindowOf(Object? modelUsage, String? model) {
    if (modelUsage is! Map) return null;
    int? windowOf(Object? u) => u is Map && u['contextWindow'] is num ? (u['contextWindow'] as num).toInt() : null;
    final own = windowOf(modelUsage[model]);
    if (own != null) return own;
    final all = modelUsage.values.map(windowOf).whereType<int>();
    return all.isEmpty ? null : all.reduce(max);
  }

  /// `100k` → 100000, `1M` → 1000000; null for `auto` (the model's own window).
  static int? autocompactTokens(String s) {
    final m = RegExp(r'^\s*(\d+(?:\.\d+)?)\s*([kKmM]?)\s*$').firstMatch(s);
    if (m == null) return null;
    final unit = switch (m[2]!.toLowerCase()) {
      'k' => 1000,
      'm' => 1000000,
      _ => 1,
    };
    return (double.parse(m[1]!) * unit).round();
  }

  /// CLI session arguments for starting, resuming, or forking this Claude Code session.
  /// Once [sessionId] exists on disk, later restarts always resume it instead of re-forking.
  List<String> buildSessionArgs({bool Function(String id)? exists}) {
    final check = exists ?? sessionExists;
    if (check(sessionId)) {
      forkFromSessionId = null;
      return ['--resume', sessionId];
    }
    final forkSource = forkFromSessionId;
    if (forkSource != null && forkSource.isNotEmpty && check(forkSource)) {
      return ['--resume', forkSource, '--fork-session', '--session-id', sessionId];
    }
    return ['--session-id', sessionId];
  }

  /// Whether Claude Code has a saved transcript for [id] (any project directory).
  static bool sessionExists(String id) {
    final root = Directory('${HostPlatform.homeDir()}/.claude/projects');
    if (!root.existsSync()) return false;
    for (final d in root.listSync().whereType<Directory>()) {
      if (File('${d.path}/$id.jsonl').existsSync()) return true;
    }
    return false;
  }

  /// A random UUID v4 for a new session.
  static String newSessionId() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  static bool _hasText(Map<String, dynamic> ev) {
    final content = (ev['message'] as Map<String, dynamic>?)?['content'];
    if (content is String) return true;
    return content is List && content.any((b) => b is Map && b['type'] == 'text');
  }

  static String _shortName(String name) => name.startsWith(_prefix) ? name.substring(_prefix.length) : name;
}
