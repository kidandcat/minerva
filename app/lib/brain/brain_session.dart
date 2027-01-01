import 'dart:async';
import 'dart:typed_data';
import '../app/host_platform.dart';
import '../mcp/display_mcp_server.dart';

import 'antigravity_session.dart';
import 'claude_session.dart';
import 'codex_session.dart';
import 'fallback.dart';
import 'models.dart';
import 'omlx_session.dart';

/// Events from a brain's turn, as the app needs them.
sealed class BrainEvent {}

class TextDelta extends BrainEvent {
  TextDelta(this.text);
  final String text;
}

/// A tool call started streaming (name without the MCP server prefix for Minerva's tools).
class ToolStart extends BrainEvent {
  ToolStart(this.index, this.name);
  final int index;
  final String name;
}

/// Accumulated (partial) JSON arguments of the tool call at [index].
class ToolInput extends BrainEvent {
  ToolInput(this.index, this.name, this.partialJson);
  final int index;
  final String name;
  final String partialJson;
}

/// The brain is compacting the conversation (true) or finished doing so (false).
class Compacting extends BrainEvent {
  Compacting(this.active);
  final bool active;
}

/// A compaction asked for with [BrainSession.compact] ended: [ok] when the conversation was
/// summarized ([before] and [after]: its tokens, when the agent says), else [error] says why
/// (canceled for a message, nothing to compact, the API failed…).
class Compacted extends BrainEvent {
  Compacted({required this.ok, this.before, this.after, this.error});
  final bool ok;
  final int? before;
  final int? after;
  final String? error;
}

/// How full the conversation's context is: [tokens] at the latest model call, of [window] (the
/// model's window, or less when the agent compacts on its own before it fills).
class ContextUse {
  const ContextUse(this.tokens, this.window);
  final int tokens;
  final int window;

  double get fraction => window <= 0 ? 0 : tokens / window;

  @override
  String toString() => '${(fraction * 100).round()}% (${tokens ~/ 1000}k of ${window ~/ 1000}k tokens)';
}

/// The brain took a message sent with [BrainSession.send] into the conversation, either as a new
/// turn or attached to the turn in progress (only with `replayUserMessages`).
class MessageTaken extends BrainEvent {}

/// The agent's description of itself (only with `describe`): [catalog] holds the models it offers;
/// [info] is its raw answer (Claude Code's initialize answer also says whether fast mode is on).
class Described extends BrainEvent {
  Described(this.info, {this.catalog});
  final Map<String, dynamic> info;
  final ModelCatalog? catalog;
}

/// Claude Code's fast mode state after a turn: fast mode can turn off once a request finds the
/// account can't use it (only [reason] then says why, e.g. `extra_usage_disabled`).
class FastModeState extends BrainEvent {
  FastModeState({required this.on, this.reason});
  final bool on;
  final String? reason;
}

class TurnDone extends BrainEvent {
  TurnDone({required this.interrupted, this.error, this.result = '', ProviderLimit? limit})
    : limit = limit ?? (interrupted ? null : limitIn(error));
  final bool interrupted;
  final String? error;

  /// The turn failed because the provider reached its usage limit (or lost its login): another
  /// provider should take over (see [ProviderLimits]). From the agent's own signal when it has one,
  /// else read from [error].
  final ProviderLimit? limit;

  /// The turn's final text (what a worker reports back).
  final String result;
}

/// A long-lived headless agent the conversation (or a worker) runs on, kept warm between turns,
/// with Minerva's tools from an MCP server. One per [BrainProvider]: [ClaudeSession] (Claude
/// Code), [AntigravitySession] (Antigravity's `agy acp`) and [CodexSession] (`codex app-server`).
abstract interface class BrainSession {
  /// Starts (or resumes) [sessionId] for a provider: see [ClaudeSession], [AntigravitySession]
  /// and [CodexSession]. [fileTools]: allow the agent's own read-only file tools besides the
  /// web (workers); [onSessionId] is told the conversation's id when the agent picks it.
  /// [toolSearch]: Claude Code loads the MCP tools not marked to load upfront on demand.
  static BrainSession create({
    required BrainProvider provider,
    required String model,
    required String? effort,
    required bool fast,
    required String systemPrompt,
    required String mcpUrl,
    required String workDir,
    required String? sessionId,
    void Function(String id)? onSessionId,
    String? forkFromSessionId,
    bool allowCrashRetry = true,
    bool describe = false,
    bool fileTools = false,
    bool toolSearch = false,
    String autocompact = '100k',
    bool replayUserMessages = false,
    OmlxConfig? omlxConfig,
    List<McpTool> tools = const [],
    ToolHandler? toolHandler,
    Future<Uint8List?> Function(Uint8List png)? toJpeg,
    String? omlxSessionsDir,
    OmlxStreamPost? omlxPost,
  }) {
    switch (provider) {
      case BrainProvider.claude:
        final id = sessionId ?? ClaudeSession.newSessionId();
        if (sessionId == null) onSessionId?.call(id);
        return ClaudeSession(
          model: model,
          effort: effort,
          fast: fast,
          describe: describe,
          systemPrompt: systemPrompt,
          mcpUrl: mcpUrl,
          workDir: workDir,
          sessionId: id,
          forkFromSessionId: sessionId == null ? forkFromSessionId : null,
          onSessionId: onSessionId,
          allowCrashRetry: allowCrashRetry,
          builtinTools: fileTools ? const ['Read', 'Glob', 'Grep', 'WebSearch', 'WebFetch'] : const ['WebSearch', 'WebFetch'],
          toolSearch: toolSearch,
          autocompact: autocompact,
          replayUserMessages: replayUserMessages,
        );
      case BrainProvider.antigravity:
        return AntigravitySession(
          model: model,
          describe: describe,
          systemPrompt: systemPrompt,
          mcpUrl: mcpUrl,
          workDir: workDir,
          sessionId: sessionId,
          forkFromSessionId: sessionId == null ? forkFromSessionId : null,
          onSessionId: onSessionId,
          allowCrashRetry: allowCrashRetry,
          builtinTools: fileTools ? AntigravitySession.fileTools : AntigravitySession.webTools,
          replayUserMessages: replayUserMessages,
        );
      case BrainProvider.codex:
        return CodexSession(
          model: model,
          effort: effort,
          fast: fast,
          describe: describe,
          systemPrompt: systemPrompt,
          mcpUrl: mcpUrl,
          workDir: workDir,
          sessionId: sessionId,
          forkFromSessionId: sessionId == null ? forkFromSessionId : null,
          onSessionId: onSessionId,
          allowCrashRetry: allowCrashRetry,
          fileTools: fileTools,
          replayUserMessages: replayUserMessages,
        );
      case BrainProvider.omlx:
        if (omlxConfig == null) {
          throw StateError('oMLX provider is not configured (set omlx.api_key / omlx.base_url)');
        }
        return OmlxSession(
          config: omlxConfig,
          model: model,
          describe: describe,
          systemPrompt: systemPrompt,
          tools: tools,
          handler: toolHandler,
          toJpeg: toJpeg,
          sessionId: sessionId,
          forkFromSessionId: sessionId == null ? forkFromSessionId : null,
          onSessionId: onSessionId,
          sessionsDir: omlxSessionsDir,
          replayUserMessages: replayUserMessages,
          streamPost: omlxPost,
        );
    }
  }

  Stream<BrainEvent> get events;

  /// A turn is in progress.
  bool get busy;

  /// The agent's process is up.
  bool get running;

  /// Last stderr lines, for diagnostics.
  String get stderrTail;

  /// Starts the agent, resuming its conversation if it has one. Concurrent calls share one start.
  Future<void> start();

  /// Sends a user message: a new turn, or one the agent folds into the turn in progress.
  Future<void> send(String text);

  /// Stops the turn in progress (its [TurnDone] comes with `interrupted`).
  void interrupt();

  /// How full the context was at the latest turn, or null when not known (no turn since the
  /// start or the last compaction, or the agent does not say).
  ContextUse? get contextUse;

  /// Starts compacting the conversation between turns: false when it can't (a turn or another
  /// compaction is running, or the agent has no way). It ends with [Compacted]; a message sent
  /// meanwhile cancels it and goes right after, so it never delays a turn for long.
  bool compact();

  /// Switches the model, effort or fast mode, keeping the conversation.
  void reconfigure({required String model, required String? effort, required bool fast});

  void dispose();
}

/// Optional interface for [BrainSession] implementations backed by a local child process.
abstract interface class ProcessBackedSession {
  /// PID of the running agent process, or null when not started / already exited.
  int? get processPid;
}

/// Non-breaking access to a session's backing process PID (null for API-only or fake sessions).
extension BrainSessionProcess on BrainSession {
  int? get processPid =>
      this is ProcessBackedSession ? (this as ProcessBackedSession).processPid : null;
}

/// Optional interface for [BrainSession] implementations that support detaching an in-flight
/// turn to the background and forking a new session from their transcript.
abstract interface class DetachableSession {
  /// The provider's active session/thread identifier, if assigned.
  String? get currentSessionId;

  /// Disables automatic mid-turn crash retry (detached turns must not replay side effects).
  void disableCrashRetry();
}

/// Non-breaking helpers for detaching and inspecting [BrainSession] implementations.
extension BrainSessionDetach on BrainSession {
  String? get currentSessionId =>
      this is DetachableSession ? (this as DetachableSession).currentSessionId : null;

  void disableCrashRetry() {
    if (this is DetachableSession) (this as DetachableSession).disableCrashRetry();
  }
}

/// The user's login-shell environment (so PATH finds the agents from a GUI app), without
/// variables inherited from a parent Claude Code session (effort, session ids, sockets).
Future<Map<String, String>> loginEnvironment() => HostPlatform.loginEnvironment();

/// The path of [cmd] on [path] or in the usual install folders, else null.
String? findExecutable(String cmd, String path) => HostPlatform.findExecutable(cmd, path);
