import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app/host_platform.dart';
import 'brain_session.dart';
import 'models.dart';

/// A long-lived `agy acp` process: Google Antigravity's CLI as an Agent Client Protocol server
/// (JSON-RPC over stdio), kept warm between turns, with Minerva's tools from our MCP server.
///
/// It runs on the user's Antigravity subscription: `agy` signs in with their Google account (run
/// `agy` once in a terminal), never with an API key. The conversation is Antigravity's own: new
/// ones get their id from it ([onSessionId]), and [sessionId] is resumed on the next start
/// (`session/resume`, without replaying the history), so it survives restarts.
///
/// Antigravity has its own tools (shell, file edits, browser, subagents…) that can't be turned
/// off per session: they ask for permission, and only [builtinTools] and Minerva's MCP tools get
/// it. The rest are refused, so commands go through Minerva's (with the vault's placeholders).
///
/// An image that a Minerva tool returns never reaches the model: agy saves it in the conversation's
/// own folder ([conversationsDir]) and shows only `[Resource offloaded to file:///…/media_0.jpg]`.
/// Antigravity's `read_file` shows it to the model; it may read those files even when [builtinTools]
/// leaves it out (the brain), so Minerva's guards on other files still hold.
class AntigravitySession implements BrainSession, ProcessBackedSession, DetachableSession {
  AntigravitySession({
    required this.model,
    required this.systemPrompt,
    required this.mcpUrl,
    required this.workDir,
    this.sessionId,
    this.forkFromSessionId,
    this.onSessionId,
    this.allowCrashRetry = true,
    this.describe = false,
    this.builtinTools = webTools,
    this.replayUserMessages = false,
    this.executable,
    this.conversationsDir,
    this.maxRefusedToolRetries = 2,
  });

  /// Antigravity model id, thinking level included (`gemini-4-neon-low`; see
  /// [ModelChoice.resolve]). Change it with [reconfigure].
  String model;

  final String systemPrompt;
  final String mcpUrl;
  final String workDir;

  /// Antigravity conversation id; null until it creates one.
  String? sessionId;

  /// Optional source conversation id to fork via ACP `session/fork` when [sessionId] is null.
  String? forkFromSessionId;
  final void Function(String id)? onSessionId;

  /// Whether a mid-turn process crash restarts and replays the in-flight prompt once.
  bool allowCrashRetry;

  @override
  String? get currentSessionId => sessionId;

  @override
  void disableCrashRetry() => allowCrashRetry = false;

  /// Emit a [Described] event with the models at every start.
  final bool describe;

  /// Antigravity's own tools that may run, besides Minerva's MCP tools.
  final Set<String> builtinTools;

  /// Emit [MessageTaken] for each sent message as it goes to Antigravity (a message sent while a
  /// turn runs steers that turn instead of getting its own).
  final bool replayUserMessages;

  /// The `agy` to run instead of the one on the PATH (tests).
  final String? executable;

  /// Where Antigravity keeps each conversation's files (`<dir>/<sessionId>/`, with the offloaded
  /// images under `.system_generated/steps/<n>/`); `~/.gemini/antigravity-cli/brain` by default.
  final String? conversationsDir;

  /// Max automatic continuation prompts sent within a single turn when `agy acp` cancels the
  /// cascade right after Minerva refuses one of Antigravity's native tools.
  final int maxRefusedToolRetries;

  static const webTools = {'search_web', 'read_url_content'};

  /// The read-only file tools: `read_file` (agy 1.5.20, files and images), and the older agys' names.
  static const fileTools = {...webTools, 'read_file', 'view_file', 'list_dir', 'grep_search', 'find_by_name'};

  static const server = 'minerva';
  static const _prefix = 'mcp_${server}_';

  final _events = StreamController<BrainEvent>.broadcast();
  @override
  Stream<BrainEvent> get events => _events.stream;

  Process? _proc;
  @override
  int? get processPid => _proc?.pid;
  @override
  bool busy = false;
  Future<void>? _starting;
  bool _ready = false;

  int _nextId = 1;
  final _pending = <int, Completer<Map<String, dynamic>>>{};

  /// The prompt request whose answer ends the turn in progress (the latest one sent), and the
  /// one being cancelled.
  int? _turn;
  int? _cancelling;
  bool _discard = false;
  bool _modelPending = false;

  /// The message of the turn in progress, and whether it was already re-sent after a crash.
  String? _inFlight;
  bool _retried = false;

  /// Antigravity native tool names refused during the current turn, and how many automatic
  /// continuation prompts were already sent for refused-tool cancellations in this turn.
  final _refusedTools = <String>[];
  int _refusedRetries = 0;

  /// The turn's text since its last tool call (its final message: what a worker reports).
  final _reply = StringBuffer();

  /// The model API's error that ended the turn in progress, if any (see [apiError]).
  String? _apiError;
  final _toolIndex = <String, int>{};
  final _toolJson = <String, String>{};
  final _log = StringBuffer();

  @override
  String get stderrTail => _log.toString();

  @override
  bool get running => _proc != null;

  @override
  Future<void> start() => _starting ??= _start().whenComplete(() => _starting = null);

  Future<void> _start() async {
    final env = await loginEnvironment();
    final agy = executable ?? findExecutable('agy', HostPlatform.pathValue(env));
    if (agy == null) throw StateError(notInstalled);
    // The CLI updates itself on its own schedule, not in the middle of a conversation.
    env['AGY_CLI_DISABLE_AUTO_UPDATE'] = 'true';
    await Directory(workDir).create(recursive: true);
    final p = await HostPlatform.startIsolated(
      agy,
      ['acp'],
      workingDirectory: workDir,
      environment: env,
      includeParentEnvironment: false,
      runInShell: HostPlatform.needsShell(agy),
    );
    _proc = p;
    _ready = false;
    p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
    p.stderr.transform(utf8.decoder).listen(_addLog);
    unawaited(p.exitCode.then((code) => _exited(p, code)));
    try {
      final init = await _request('initialize', {
        'protocolVersion': 1,
        'clientCapabilities': {
          'fs': {'readTextFile': false, 'writeTextFile': false},
          'terminal': false,
        },
        'clientInfo': {'name': 'minerva', 'version': '1'},
      });
      final params = {
        'cwd': workDir,
        'mcpServers': [
          {'type': 'http', 'name': server, 'url': mcpUrl, 'headers': <Object>[]},
        ],
        '_meta': {
          'antigravity': {
            'systemPrompt': {'append': '$systemPrompt\n\n${toolsSection(builtinTools)}'},
          },
        },
      };
      Map<String, dynamic>? session;
      final id = sessionId;
      if (id != null) {
        try {
          session = await _request('session/resume', {...params, 'sessionId': id});
        } on AcpError catch (e) {
          // Gone (deleted by the user, or another Antigravity install): start a new one.
          if (!e.notFound) rethrow;
          _addLog('antigravity: session $id not found, starting a new one\n');
          sessionId = null;
        }
      }
      if (sessionId == null && forkFromSessionId != null) {
        final sourceId = forkFromSessionId!;
        forkFromSessionId = null;
        try {
          session = await _request('session/fork', {...params, 'sessionId': sourceId});
          final created = session['sessionId'] as String;
          sessionId = created;
          onSessionId?.call(created);
        } on AcpError catch (e) {
          _addLog('antigravity: could not fork session $sourceId (${e.message}), starting a new one\n');
        }
      }
      if (sessionId == null) {
        session = await _request('session/new', params);
        final created = session['sessionId'] as String;
        sessionId = created;
        onSessionId?.call(created);
      }
      _ready = true;
      if (describe) {
        final listed = session!['models'];
        final models = listed is Map ? listed['availableModels'] : null;
        if (models is List && models.isNotEmpty) {
          final version = ((init['agentInfo'] as Map?)?['version'] as String?) ?? '';
          _events.add(Described(session, catalog: ModelCatalog.antigravity(version: version, models: _pairs(models))));
        }
      }
      await _applyModel();
    } on AcpError catch (e) {
      dispose();
      throw StateError(e.authRequired ? notSignedIn : 'antigravity: ${e.message}');
    } catch (_) {
      dispose();
      rethrow;
    }
  }

  static const notInstalled = '`agy` not found. Install the Antigravity CLI and sign in first (run agy once).';
  static const notSignedIn = 'Antigravity is not signed in: run agy in a terminal and log in with Google.';

  /// Message sent automatically when `agy acp` cancels a turn after Minerva refuses a native tool.
  static String refusedToolPrompt(List<String> tools) {
    final names = tools.join(', ');
    return '[Minerva] Permission for Antigravity native tool(s) ($names) was automatically denied '
        'by Minerva (not by the user), which also cancelled the turn and any parallel tool calls '
        'in that batch. Native Antigravity editing and shell tools are disabled by design. '
        'Check what actually took effect, then perform the action and continue your task using '
        'Minerva\'s MCP tools (mcp_${server}_write_file, mcp_${server}_run_command, '
        'mcp_${server}_read_file, mcp_${server}_list_dir) instead.';
  }

  /// What Antigravity is told about its tools, after Minerva's prompt.
  static String toolsSection(Set<String> builtins, {HostOs? os}) {
    final device = HostPlatform.deviceLabel(os);
    final anyFile = builtins.contains('read_file');
    final allowed = [...builtins, if (!anyFile) "read_file (only for this conversation's own files, below)"];
    return '''
Tools in this session:
- Minerva's tools are the ones named mcp_${server}_<name>: mcp_${server}_show is show, mcp_${server}_run_command is run_command, and so on. Use them for everything Minerva's prompt describes.
- Of Antigravity's own tools only ${allowed.join(', ')} are allowed; any other is refused and cancels the whole batch of tool calls. Never call Antigravity's edit_file, write_file, run_command, browser, subagent, workflow or scheduling tools: use Minerva's mcp_${server}_write_file and mcp_${server}_run_command instead (and include this rule in any exit_plan_mode plan).
- An image from Minerva's tools (camera, mcp_${server}_read_file, snapshot…) reaches you only as "[Resource offloaded to file:///…/media_0.jpg]". To see it, call read_file with that file's absolute path. ${anyFile ? 'read_file shows any other image on the $device too.' : 'For another image on the $device, open it with mcp_${server}_read_file first, then read_file its offloaded copy.'}'''
        .trim();
  }

  void _exited(Process p, int code) {
    if (_proc != p) return;
    _proc = null;
    _ready = false;
    final turn = _turn;
    _turn = null;
    _cancelling = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(AcpError(-1, 'agy exited ($code)'));
    }
    _pending.clear();
    if (!busy || turn == null) return;
    final pending = _inFlight;
    if (pending != null && allowCrashRetry && !_retried && !_discard) {
      // The process died mid-turn (killed, crashed): restart it, resuming the same conversation,
      // and send the turn again once before reporting an error.
      _retried = true;
      busy = false;
      unawaited(send(pending));
      return;
    }
    busy = false;
    _inFlight = null;
    _retried = false;
    _refusedTools.clear();
    _refusedRetries = 0;
    _events.add(TurnDone(interrupted: _discard, error: _discard ? null : 'agy exited ($code): ${stderrTail.trim()}'));
  }

  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {
    if (model == this.model) return;
    this.model = model;
    if (!_ready) return; // applied when the session starts
    if (busy) {
      _modelPending = true;
    } else {
      unawaited(_applyModel());
    }
  }

  Future<void> _applyModel() async {
    _modelPending = false;
    try {
      await _request('session/set_model', {'sessionId': sessionId, 'modelId': model});
    } catch (e) {
      // An unknown model (no longer offered): the session keeps the one it had.
      _addLog('antigravity: could not switch to $model: $e\n');
    }
  }

  @override
  Future<void> send(String text) async {
    try {
      if (_starting != null) await _starting;
      if (_proc == null || !_ready) await start();
    } catch (e) {
      busy = false;
      _events.add(TurnDone(interrupted: false, error: 'antigravity start failed: $e'));
      return;
    }
    // A cancelled turn closes within a few ms; Antigravity refuses a prompt until it has.
    for (var i = 0; i < 300 && _cancelling != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    busy = true;
    _discard = false;
    _apiError = null;
    _refusedTools.clear();
    if (!_retried) _refusedRetries = 0;
    _inFlight = text;
    final id = _nextId++;
    // A prompt sent while a turn runs steers it: the earlier prompt is answered at once and this
    // one ends the turn.
    _turn = id;
    if (replayUserMessages) _events.add(MessageTaken());
    unawaited(_call(id, 'session/prompt', {
      'sessionId': sessionId,
      'prompt': [
        {'type': 'text', 'text': text},
      ],
    }).then((r) => _promptDone(id, r, null), onError: (Object e) => _promptDone(id, null, e)));
  }

  void _promptDone(int id, Map<String, dynamic>? result, Object? error) {
    if (_cancelling == id) _cancelling = null;
    if (id != _turn) return; // steered into a later prompt, or the process died
    final refused = List<String>.of(_refusedTools);
    _refusedTools.clear();
    final discarded = _discard;
    final stop = result?['stopReason'];
    final text = _reply.toString().trim();
    final apiError = _apiError;
    // agy acp 1.6.7 internally calls CancelCascadeInvocation when a permission request receives
    // reject_once, aborting the turn and resolving session/prompt with end_turn and empty text.
    final cancelledByRefusal = !discarded &&
        refused.isNotEmpty &&
        error == null &&
        apiError == null &&
        (stop == 'cancelled' || (stop != 'refusal' && text.isEmpty));
    if (cancelledByRefusal && _proc != null && _ready && _refusedRetries < maxRefusedToolRetries) {
      _refusedRetries++;
      final followUp = refusedToolPrompt(refused);
      _reply.clear();
      _toolIndex.clear();
      _toolJson.clear();
      _apiError = null;
      _inFlight = followUp;
      _retried = false;
      final nextId = _nextId++;
      _turn = nextId;
      _addLog('antigravity: auto-resuming after refused native tool(s) ${refused.join(', ')} '
          '(retry $_refusedRetries/$maxRefusedToolRetries)\n');
      unawaited(_call(nextId, 'session/prompt', {
        'sessionId': sessionId,
        'prompt': [
          {'type': 'text', 'text': followUp},
        ],
      }).then((r) => _promptDone(nextId, r, null), onError: (Object e) => _promptDone(nextId, null, e)));
      return;
    }
    _turn = null;
    busy = false;
    _inFlight = null;
    _retried = false;
    _refusedRetries = 0;
    _discard = false;
    _reply.clear();
    _toolIndex.clear();
    _toolJson.clear();
    _apiError = null;
    final interrupted = discarded || (!cancelledByRefusal && stop == 'cancelled');
    String? err;
    if (!interrupted) {
      if (apiError != null) {
        err = 'antigravity: $apiError';
      } else if (error != null) {
        err = error is AcpError && error.authRequired ? notSignedIn : '$error';
      } else if (cancelledByRefusal) {
        err = 'antigravity: turn cancelled after native tool (${refused.join(', ')}) was refused; '
            'use mcp_${server}_write_file or mcp_${server}_run_command';
      } else if (stop == 'refusal') {
        err = 'antigravity refused the request';
      }
    }
    _events.add(TurnDone(interrupted: interrupted, error: err, result: text));
    if (_modelPending) unawaited(_applyModel());
  }

  @override
  void interrupt() {
    if (!busy || _proc == null) return;
    _discard = true;
    _cancelling = _turn;
    _notify('session/cancel', {'sessionId': sessionId});
  }

  /// Antigravity says neither how full the context is nor has a way to compact it on request.
  @override
  ContextUse? get contextUse => null;

  @override
  bool compact() => false;

  @override
  void dispose() {
    final p = _proc;
    _proc = null;
    _ready = false;
    HostPlatform.stopProcess(p);
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(AcpError(-1, 'closed'));
    }
    _pending.clear();
  }

  // ---------------------------------------------------------------- JSON-RPC

  Future<Map<String, dynamic>> _request(String method, Map<String, Object?> params) =>
      _call(_nextId++, method, params);

  Future<Map<String, dynamic>> _call(int id, String method, Map<String, Object?> params) {
    final c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    _write({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
    return c.future;
  }

  void _notify(String method, Map<String, Object?> params) =>
      _write({'jsonrpc': '2.0', 'method': method, 'params': params});

  void _write(Map<String, Object?> msg) {
    try {
      _proc?.stdin.writeln(jsonEncode(msg));
    } catch (e) {
      _addLog('antigravity: write failed: $e\n');
    }
  }

  void _addLog(String s) {
    _log.write(s);
    if (_log.length > 4000) {
      final tail = _log.toString().substring(_log.length - 2000);
      _log
        ..clear()
        ..write(tail);
    }
  }

  void _onLine(String line) {
    Map<String, dynamic> m;
    try {
      m = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final method = m['method'];
    if (method == null) {
      final c = _pending.remove(m['id']);
      if (c == null || c.isCompleted) return;
      final error = m['error'];
      if (error is Map) {
        c.completeError(AcpError((error['code'] as num?)?.toInt() ?? 0, '${error['message'] ?? error}'));
      } else {
        final r = m['result'];
        c.complete(r is Map ? r.cast<String, dynamic>() : <String, dynamic>{});
      }
      return;
    }
    final params = m['params'] is Map ? (m['params'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    if (m.containsKey('id')) {
      _answer(m['id'], method as String, params);
    } else if (method == 'session/update' && params['sessionId'] == sessionId && params['update'] is Map) {
      _onUpdate((params['update'] as Map).cast<String, dynamic>());
    }
  }

  /// Requests from Antigravity: tool permissions (Minerva's tools, [builtinTools] and `read_file` of
  /// the conversation's own files get it, the rest are refused); nothing else is offered (files
  /// and terminals are not the client's here).
  void _answer(Object? id, String method, Map<String, dynamic> params) {
    if (method != 'session/request_permission') {
      _write({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': -32601, 'message': 'not supported by Minerva: $method'},
      });
      return;
    }
    final call = params['toolCall'] is Map ? params['toolCall'] as Map : const {};
    final name = '${call['name'] ?? ''}';
    final allow = name.startsWith(_prefix) || builtinTools.contains(name) || (name == 'read_file' && _ownFiles(call));
    final options = [for (final o in params['options'] as List? ?? const []) if (o is Map) o];
    // Once: "always" would be saved in the user's own Antigravity settings.
    final kinds = allow ? ['allow_once', 'allow_always'] : ['reject_once', 'reject_always'];
    Map? pick;
    for (final k in kinds) {
      pick ??= options.where((o) => o['kind'] == k).firstOrNull;
    }
    if (!allow) {
      _addLog('antigravity: refused its own tool $name\n');
      if (_turn != null && !_discard && name.isNotEmpty) {
        if (!_refusedTools.contains(name)) _refusedTools.add(name);
        // Drop pre-tool text so an aborted batch after denial is never mistaken for a final reply.
        _reply.clear();
      }
    }
    _write({
      'jsonrpc': '2.0',
      'id': id,
      'result': {
        'outcome': pick == null ? {'outcome': 'cancelled'} : {'outcome': 'selected', 'optionId': pick['optionId']},
      },
    });
  }

  /// Whether [call] names only files inside this conversation's own folder (symbolic links and `..`
  /// resolved), such as the images agy offloaded from Minerva's tools.
  bool _ownFiles(Map call) {
    final id = sessionId;
    if (id == null) return false;
    final paths = [
      for (final l in call['locations'] as List? ?? const []) if (l is Map) l['path'],
      for (final input in [call['rawInput'], call['args']]) if (input is Map) input['Path'],
    ].whereType<String>();
    final dir = conversationsDir ?? '${HostPlatform.homeDir()}/.gemini/antigravity-cli/brain';
    final base = _realPath('$dir/$id');
    final sep = Platform.pathSeparator;
    return base != null && paths.isNotEmpty && paths.every((p) => _realPath(p)?.startsWith('$base$sep') ?? false);
  }

  /// [path] (or a `file://` URI) with symbolic links and `..` resolved; null when it doesn't exist.
  static String? _realPath(String path) {
    try {
      final file = path.startsWith('file://') ? Uri.parse(path).toFilePath() : path;
      return FileSystemEntity.typeSync(file) == FileSystemEntityType.notFound
          ? null
          : File(file).resolveSymbolicLinksSync();
    } catch (_) {
      return null;
    }
  }

  void _onUpdate(Map<String, dynamic> u) {
    if (_discard || _turn == null) return;
    switch (u['sessionUpdate']) {
      case 'agent_message_chunk':
        final content = u['content'];
        if (content is Map && content['type'] == 'text' && content['text'] is String) {
          final text = content['text'] as String;
          final failed = apiError(text);
          if (failed != null) {
            // Not the model's words: an error for the turn (so a quota moves on to the fallback).
            _apiError = failed;
            _addLog('antigravity: $failed\n');
            return;
          }
          _reply.write(text);
          _events.add(TextDelta(text));
        }
      case 'tool_call' || 'tool_call_update':
        final callId = '${u['toolCallId']}';
        final name = _shortName('${u['name'] ?? u['title'] ?? ''}');
        var index = _toolIndex[callId];
        if (index == null) {
          index = _toolIndex[callId] = _toolIndex.length;
          _reply.clear();
          _events.add(ToolStart(index, name));
        }
        final input = u['rawInput'];
        if (input is Map) {
          // Antigravity adds a one-line summary of the call for its own UI.
          var (tool, args) = (name, Map.of(input)..remove('toolSummary'));
          // A deferred tool called through the loader (DisplayMcpServer.loader) is shown as itself.
          if (name == 'use_tool' && args['name'] is String) {
            (tool, args) = (args['name'] as String, Map.of(args['args'] is Map ? args['args'] as Map : const {}));
          }
          final json = jsonEncode(args);
          if (_toolJson[callId] != json) {
            _toolJson[callId] = json;
            _events.add(ToolInput(index, tool, json));
          }
        }
    }
  }

  /// The model API's error in [text], or null when it is the model's own text. Antigravity
  /// reports a failed request (a tool schema Gemini refuses, a quota, an outage) as the turn's
  /// message, e.g. "\n⚠ INVALID_ARGUMENT (code 400): …", and ends the turn as if it went well.
  static String? apiError(String text) {
    final m = _apiErrorLine.firstMatch(text.trim());
    return m == null ? null : text.trim().substring(m.end).trim();
  }

  static final _apiErrorLine = RegExp(r'^⚠\uFE0F?\s*(?=[A-Z][A-Z_]+ \(code \d+\))');

  static String _shortName(String name) => name.startsWith(_prefix) ? name.substring(_prefix.length) : name;

  static List<(String, String)> _pairs(List models) => [
        for (final m in models)
          if (m is Map && m['modelId'] is String) (m['modelId'] as String, '${m['name'] ?? m['modelId']}'),
      ];

  /// The models of the installed Antigravity CLI (`agy models`), or null when it is missing, not
  /// signed in or offline.
  static Future<ModelCatalog?> listModels() async {
    try {
      final env = await loginEnvironment();
      final agy = findExecutable('agy', HostPlatform.pathValue(env));
      if (agy == null) return null;
      env['AGY_CLI_DISABLE_AUTO_UPDATE'] = 'true';
      Future<ProcessResult> run(List<String> args) => HostPlatform.runIsolated(agy, args,
              environment: env,
              includeParentEnvironment: false,
              workingDirectory: Directory.systemTemp.path,
              runInShell: HostPlatform.needsShell(agy))
          .timeout(const Duration(seconds: 60));
      final listed = await run(['models']);
      if (listed.exitCode != 0) return null;
      final models = <(String, String)>[
        for (final line in (listed.stdout as String).split('\n'))
          if (line.contains('\t')) (line.split('\t').first.trim(), line.split('\t').skip(1).join('\t').trim()),
      ];
      if (models.isEmpty) return null;
      final version = await run(['--version']);
      return ModelCatalog.antigravity(version: (version.stdout as String).trim(), models: models);
    } catch (_) {
      return null;
    }
  }

  /// The account's quota (`agy -p /usage`, which the CLI answers itself without a model turn):
  /// its `command.data`, or null when Antigravity is missing, not signed in or offline.
  static Future<Map<String, dynamic>?> readUsage() async {
    try {
      final env = await loginEnvironment();
      final agy = findExecutable('agy', HostPlatform.pathValue(env));
      if (agy == null) return null;
      env['AGY_CLI_DISABLE_AUTO_UPDATE'] = 'true';
      final r = await HostPlatform.runIsolated(agy, ['-p', '/usage', '--output-format', 'json'],
              environment: env,
              includeParentEnvironment: false,
              workingDirectory: Directory.systemTemp.path,
              runInShell: HostPlatform.needsShell(agy))
          .timeout(const Duration(seconds: 60));
      if (r.exitCode != 0) return null;
      final data = ((jsonDecode(r.stdout as String) as Map)['command'] as Map?)?['data'];
      return data is Map<String, dynamic> ? data : null;
    } catch (_) {
      return null;
    }
  }
}

/// A JSON-RPC error from `agy acp`.
class AcpError implements Exception {
  AcpError(this.code, this.message);
  final int code;
  final String message;

  /// ACP's "authentication required".
  bool get authRequired => code == -32000;

  /// No such session (older versions answered -32603 "Failed to read session").
  bool get notFound => code == -32002 || message.contains('not found') || message.startsWith('Failed to read session');

  @override
  String toString() => 'antigravity error $code: $message';
}
