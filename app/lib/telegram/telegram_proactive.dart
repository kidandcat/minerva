import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../l10n/l10n.dart';
import '../projects/projects.dart';
import '../store/store.dart';
import '../todos/todos.dart';
import '../usage/usage.dart';
import '../workers/workers.dart';
import 'telegram.dart';

/// Why a proactive suggestion cycle was skipped at 0 tokens.
enum ProactiveBlockReason {
  disabled,
  telegramUnreachable,
  quietHours,
  lastMessageProactive,
  workerRunning,
  assistantBusy,
  recentWorker,
  recentUserMessage,
  limitsNotGreen,
  cooldown,
}

/// One candidate proactive task returned by the model before persistence.
class ProactiveSuggestion {
  const ProactiveSuggestion({
    required this.title,
    required this.project,
    required this.why,
    required this.prompt,
  });

  final String title;

  /// Canonical project folder name, or `''` for a generic task.
  final String project;

  /// 1–2 concise lines explaining why this task is worth running next.
  final String why;

  /// Self-contained prompt ready to start a background worker.
  final String prompt;
}

/// Result of a single [TelegramProactive.checkAndSuggest] run.
class ProactiveCheckResult {
  const ProactiveCheckResult({
    this.blockedBy,
    this.sent = const [],
    this.skippedNoContext = false,
    this.failed = false,
  });

  final ProactiveBlockReason? blockedBy;
  final List<ProactiveProposal> sent;
  final bool skippedNoContext;
  final bool failed;

  bool get didSend => sent.isNotEmpty;
}

/// Proactive Telegram suggestions with one-tap worker launch buttons.
///
/// Periodically runs a cheap 0-token check and only invokes the LLM when ALL conditions hold:
/// 1. Feature toggle enabled (persisted under [enabledKey], default `true`).
/// 2. Telegram is reachable and outside local quiet hours (`00:00–08:00` by default).
/// 3. Strict anti-spam: the last Telegram message sent by Minerva is NOT already proactive.
/// 4. No worker is running, assistant is idle, and at least [idleThreshold] (1 h) has elapsed since
///    both the last finished worker and the last user message/activity.
/// 5. Weekly usage limits are green (reusing [areWeeklyLimitsGreen] from `usage.dart`).
class TelegramProactive {
  TelegramProactive({
    required this.store,
    required this.projects,
    required this.todos,
    required this.telegram,
    required this.usage,
    required this.runningWorkersCount,
    required this.isAssistantBusy,
    required this.isEnabled,
    required this.projectsBoard,
    required this.generate,
    required this.startWorker,
    DateTime Function()? clock,
    this.idleThreshold = const Duration(hours: 1),
    this.checkInterval = const Duration(minutes: 5),
    this.emptyCooldown = const Duration(hours: 1),
    this.quietStartHour = 0,
    this.quietEndHour = 8,
    this.maxSuggestions = 4,
    String Function()? language,
  })  : _clock = clock ?? DateTime.now,
        _language = language ?? (() => speechLanguage);

  /// Store `kv` key for the Settings toggle (`'false'` when disabled; null / anything else is on).
  static const enabledKey = 'telegram_proactive';

  /// Store `kv` key for persisting whether the latest Telegram activity was proactive.
  static const lastProactiveKey = 'telegram_last_proactive';

  /// Callback data prefixes for inline launch buttons (Telegram caps `callback_data` at 64 bytes).
  static const launchPrefix = 'proactive:launch:';
  static const donePrefix = 'proactive:done:';

  static const _maxProjectsInPrompt = 12;
  static const _maxStatusChars = 1000;
  static const _maxReadmeChars = 1000;
  static const _maxFocusedStatusChars = 3000;
  static const _maxFocusedReadmeChars = 3000;

  final Store store;
  final Projects projects;
  final Todos todos;
  final Telegram? telegram;
  final UsageSource usage;
  final int Function() runningWorkersCount;
  final bool Function() isAssistantBusy;
  final bool Function() isEnabled;
  final List<ProjectInfo> Function({int limit}) projectsBoard;

  /// Generates raw model output (JSON array) given [systemPrompt] and [userPrompt].
  final Future<String?> Function(String systemPrompt, String userPrompt) generate;

  /// Launches a background worker for an accepted proposal and returns its worker id.
  final Future<int> Function(String title, String task, {String? cwd, String? origin}) startWorker;

  final DateTime Function() _clock;
  final String Function() _language;

  final Duration idleThreshold;
  final Duration checkInterval;
  final Duration emptyCooldown;
  final int quietStartHour;
  final int quietEndHour;
  final int maxSuggestions;

  Timer? _timer;
  bool _disposed = false;
  final _generating = ValueNotifier<bool>(false);
  final _generatingProject = ValueNotifier<String?>(null);
  DateTime? _cooldownUntil;
  DateTime? _lastUserActivityAt;

  /// Whether proactive suggestions are currently being generated (for UI loading indicators).
  ValueListenable<bool> get generating => _generating;

  /// Canonical project name currently generating suggestions when triggered for a single project,
  /// or null when idle or generating globally across all projects.
  ValueListenable<String?> get generatingProject => _generatingProject;

  /// Whether a proactive suggestion generation cycle is currently running.
  bool get isGenerating => _generating.value;

  /// Canonical project name currently generating suggestions, or null.
  String? get activeGeneratingProject => _generatingProject.value;

  /// Starts periodic cheap 0-token checks.
  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(checkInterval, (_) => unawaited(checkAndSuggest()));
  }

  /// Records live user interaction (voice, display, Telegram message or button tap) immediately so
  /// queued turns still count toward the idle window.
  void recordUserActivity([DateTime? at]) {
    final t = at ?? _clock();
    if (_lastUserActivityAt == null || t.isAfter(_lastUserActivityAt!)) {
      _lastUserActivityAt = t;
    }
  }

  /// Whether [now] falls inside local quiet hours (`[quietStartHour, quietEndHour)`).
  bool isQuietHours(DateTime now) {
    if (quietStartHour == quietEndHour) return false;
    final h = now.hour;
    if (quietStartHour < quietEndHour) return h >= quietStartHour && h < quietEndHour;
    return h >= quietStartHour || h < quietEndHour;
  }

  /// Latest user activity timestamp from SQLite history and in-memory live events.
  DateTime? _latestUserActivity() {
    final dbLast = store.lastUserMessageAt();
    final memLast = _lastUserActivityAt;
    if (dbLast == null) return memLast;
    if (memLast == null) return dbLast;
    return dbLast.isAfter(memLast) ? dbLast : memLast;
  }

  /// Cheap 0-token gate check. Returns `null` when eligible to generate and send suggestions, or
  /// the first [ProactiveBlockReason] blocking execution.
  ProactiveBlockReason? checkEligibility({DateTime? at, bool ignoreCooldown = false}) {
    final now = at ?? _clock();
    if (!isEnabled()) return ProactiveBlockReason.disabled;
    final tg = telegram;
    if (tg == null || !tg.reachable) return ProactiveBlockReason.telegramUnreachable;
    if (isQuietHours(now)) return ProactiveBlockReason.quietHours;
    if (tg.lastSentProactive) return ProactiveBlockReason.lastMessageProactive;
    if (runningWorkersCount() > 0) return ProactiveBlockReason.workerRunning;
    if (isAssistantBusy()) return ProactiveBlockReason.assistantBusy;

    final lastWorker = store.lastWorkerFinishedAt();
    if (lastWorker != null && now.difference(lastWorker) < idleThreshold) {
      return ProactiveBlockReason.recentWorker;
    }

    final lastUser = _latestUserActivity();
    if (lastUser != null && now.difference(lastUser) < idleThreshold) {
      return ProactiveBlockReason.recentUserMessage;
    }

    if (!areWeeklyLimitsGreen(usage.shown, now)) {
      return ProactiveBlockReason.limitsNotGreen;
    }

    if (!ignoreCooldown && _cooldownUntil != null && now.isBefore(_cooldownUntil!)) {
      return ProactiveBlockReason.cooldown;
    }

    return null;
  }

  /// Runs one full automatic check-and-suggest cycle. Spends 0 tokens whenever [checkEligibility]
  /// blocks or there are no projects / open to-dos to inspect.
  Future<ProactiveCheckResult> checkAndSuggest() => _run(manual: false);

  /// Manually triggers proactive task suggestion generation on demand, ignoring automatic
  /// eligibility gates (idle threshold, quiet hours, `lastSentProactive`, weekly limits, running
  /// workers, assistant busy, settings toggle, and Telegram reachability).
  ///
  /// When [project] is provided (non-empty), inspects ONLY that project (`README.md`, `STATUS.md`,
  /// status, stats, and project to-dos) and strictly generates up to [maxSuggestions] proposals
  /// exclusively for that project.
  ///
  /// Persists the new proposals so Minerva displays centered cards immediately, and also sends
  /// them to Telegram when reachable. Concurrent calls while already generating are ignored.
  Future<ProactiveCheckResult> triggerNow({String? project}) {
    if (_disposed) {
      return Future.value(const ProactiveCheckResult(blockedBy: ProactiveBlockReason.disabled));
    }
    recordUserActivity();
    return _run(manual: true, project: project);
  }

  String? _resolveCanonicalProject(String? project) {
    final trimmed = project?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    for (final p in projects.list()) {
      if (p.name.toLowerCase() == lower) return p.name;
    }
    for (final p in projectsBoard(limit: 200)) {
      if (p.name.toLowerCase() == lower) return p.name;
    }
    return null;
  }

  Future<ProactiveCheckResult> _run({required bool manual, String? project}) async {
    if (_disposed || _generating.value) {
      return const ProactiveCheckResult(blockedBy: ProactiveBlockReason.assistantBusy);
    }
    if (!manual) {
      final blocked = checkEligibility();
      if (blocked != null) return ProactiveCheckResult(blockedBy: blocked);
    }

    final requested = project?.trim();
    final hasRequestedProject = requested != null && requested.isNotEmpty;
    final targetProject = hasRequestedProject ? _resolveCanonicalProject(requested) : null;
    if (hasRequestedProject && targetProject == null) {
      return const ProactiveCheckResult(skippedNoContext: true);
    }

    final context = buildContext(project: targetProject);
    if (context == null) {
      return const ProactiveCheckResult(skippedNoContext: true);
    }

    _generatingProject.value = targetProject;
    _generating.value = true;
    try {
      final langName = speechLanguages[_language()] ?? 'Spanish';
      final raw = await generate(_systemPrompt(langName, maxSuggestions, project: targetProject), context);
      if (_disposed) return const ProactiveCheckResult(blockedBy: ProactiveBlockReason.disabled);
      if (raw == null || raw.trim().isEmpty) {
        if (!manual) _cooldownUntil = _clock().add(emptyCooldown);
        return const ProactiveCheckResult();
      }

      final knownProjects = targetProject != null
          ? [targetProject]
          : [for (final p in projects.list()) p.name];
      final suggestions = parseSuggestions(
        raw,
        knownProjects: knownProjects,
        max: maxSuggestions,
        requiredProject: targetProject,
      );
      if (suggestions.isEmpty) {
        if (!manual) _cooldownUntil = _clock().add(emptyCooldown);
        return const ProactiveCheckResult();
      }

      // Automatic runs re-verify gates after LLM generation in case the user interacted or a
      // worker started meanwhile. Manual triggers always deliver what the user asked for.
      if (!manual) {
        final blockedAfter = checkEligibility(at: _clock(), ignoreCooldown: true);
        if (blockedAfter != null) {
          return ProactiveCheckResult(blockedBy: blockedAfter);
        }
      }

      final sent = <ProactiveProposal>[];
      final nowMs = _clock().millisecondsSinceEpoch;
      final launchLabel = strings.proactiveButtonLaunch;
      final tg = telegram;
      final canSendTelegram = tg != null && tg.reachable;
      for (final s in suggestions) {
        final id = store.addProactiveProposal(
          title: s.title,
          project: s.project,
          why: s.why,
          prompt: s.prompt,
          createdAt: nowMs,
        );
        if (canSendTelegram) {
          final msgId = await tg.sendInteractive(
            formatProposalMessage(s),
            replyMarkup: launchMarkup(id, label: launchLabel),
            proactive: true,
          );
          if (msgId != null) {
            store.setProactiveProposalMessageId(id, msgId);
          }
        }
        final stored = store.proactiveProposalById(id);
        if (stored != null) sent.add(stored);
      }
      _cooldownUntil = null;
      return ProactiveCheckResult(sent: sent);
    } catch (e) {
      debugPrint('telegram proactive: generation failed: $e');
      if (!manual) _cooldownUntil = _clock().add(emptyCooldown);
      return const ProactiveCheckResult(failed: true);
    } finally {
      if (!_disposed) {
        _generatingProject.value = null;
        _generating.value = false;
      }
    }
  }

  /// Atomically claims and launches proposal [id] from Minerva's UI (macOS or phone), updating
  /// its Telegram inline button to `✅ Lanzada` if the proposal was also sent to Telegram.
  /// Returns the launched worker id, or null if the proposal was unavailable or failed to start.
  Future<int?> launchProposal(int id, {String? origin}) async {
    recordUserActivity();
    final proposal = store.proactiveProposalById(id);
    if (proposal == null) return null;
    if (!store.claimProactiveProposal(proposal.id)) return null;

    String? cwd;
    if (proposal.project.isNotEmpty) {
      cwd = projects.resolve(proposal.project);
      if (cwd == null) {
        store.revertProactiveProposalPending(proposal.id);
        return null;
      }
    }

    try {
      final wid = await startWorker(
        proposal.title,
        proposal.prompt,
        cwd: cwd,
        origin: origin ?? 'Minerva proactive proposal #${proposal.id}',
      );
      store.markProactiveProposalLaunched(
        proposal.id,
        workerId: wid,
        launchedAt: _clock().millisecondsSinceEpoch,
      );
      if (proposal.telegramMessageId != null && telegram != null) {
        await telegram!.editMessageReplyMarkup(
          proposal.telegramMessageId!,
          replyMarkup: launchedMarkup(proposal.id, label: strings.proactiveButtonLaunched),
        );
      }
      return wid;
    } catch (e) {
      debugPrint('telegram proactive: failed to launch worker for proposal ${proposal.id}: $e');
      store.revertProactiveProposalPending(proposal.id);
      return null;
    }
  }

  /// Marks pending proposal [id] as dismissed so it disappears from Minerva's UI without launching.
  bool dismissProposal(int id) {
    recordUserActivity();
    return store.dismissProactiveProposal(id);
  }

  /// Handles Telegram inline keyboard clicks for proactive launch buttons. Returns true if the
  /// callback query belonged to this feature.
  Future<bool> handleCallbackQuery(TelegramCallbackQuery query) async {
    final tg = telegram;
    if (tg == null) return false;
    final data = query.data.trim();
    if (data.startsWith(donePrefix)) {
      await tg.answerCallbackQuery(query.id, text: strings.proactiveAlreadyLaunched);
      return true;
    }
    if (!data.startsWith(launchPrefix)) return false;

    recordUserActivity();
    final id = int.tryParse(data.substring(launchPrefix.length));
    final proposal = id == null ? null : store.proactiveProposalById(id);
    if (proposal == null) {
      await tg.answerCallbackQuery(query.id, text: strings.proactiveNotFound);
      return true;
    }

    final messageId = query.messageId ?? proposal.telegramMessageId;
    if (!store.claimProactiveProposal(proposal.id)) {
      final current = store.proactiveProposalById(proposal.id);
      if (current != null && current.isDismissed) {
        await tg.answerCallbackQuery(query.id, text: strings.proactiveNotFound);
        if (messageId != null) {
          await tg.editMessageReplyMarkup(messageId);
        }
        return true;
      }
      await tg.answerCallbackQuery(query.id, text: strings.proactiveAlreadyLaunched);
      if (messageId != null) {
        await tg.editMessageReplyMarkup(
          messageId,
          replyMarkup: launchedMarkup(proposal.id, label: strings.proactiveButtonLaunched),
        );
      }
      return true;
    }

    String? cwd;
    if (proposal.project.isNotEmpty) {
      cwd = projects.resolve(proposal.project);
      if (cwd == null) {
        store.revertProactiveProposalPending(proposal.id);
        await tg.answerCallbackQuery(query.id, text: strings.proactiveProjectMissing, showAlert: true);
        return true;
      }
    }

    try {
      final wid = await startWorker(
        proposal.title,
        proposal.prompt,
        cwd: cwd,
        origin: 'Telegram proactive proposal #${proposal.id}',
      );
      store.markProactiveProposalLaunched(
        proposal.id,
        workerId: wid,
        launchedAt: _clock().millisecondsSinceEpoch,
      );
      await tg.answerCallbackQuery(query.id, text: strings.proactiveLaunchedToast(wid));
      if (messageId != null) {
        await tg.editMessageReplyMarkup(
          messageId,
          replyMarkup: launchedMarkup(proposal.id, label: strings.proactiveButtonLaunched),
        );
      }
    } catch (e) {
      debugPrint('telegram proactive: failed to launch worker for proposal ${proposal.id}: $e');
      store.revertProactiveProposalPending(proposal.id);
      await tg.answerCallbackQuery(query.id, text: strings.proactiveLaunchFailed, showAlert: true);
    }
    return true;
  }

  /// Builds a compact context prompt from active projects (`STATUS.md`, `README.md`, status, stats,
  /// open project to-dos), generic open to-dos, and recent proactive proposals.
  ///
  /// When [project] is provided (non-empty), includes ONLY that project's metadata, docs, open
  /// to-dos, and recent proposals (omitting all other projects and generic to-dos). Returns null
  /// when the requested project cannot be resolved or there is no context to inspect.
  String? buildContext({String? project}) {
    final requested = project?.trim();
    if (requested != null && requested.isNotEmpty) {
      return _buildProjectContext(requested);
    }

    final board = projectsBoard(limit: 40);
    final genericTodos = todos.openGeneric();
    if (board.isEmpty && genericTodos.isEmpty) return null;

    // Pick top active projects, plus any project that still has open to-dos.
    final selected = <ProjectInfo>[];
    final seen = <String>{};
    for (final p in board) {
      if (selected.length < _maxProjectsInPrompt) {
        selected.add(p);
        seen.add(p.name.toLowerCase());
      } else if (p.openTodoCount > 0 && seen.add(p.name.toLowerCase())) {
        selected.add(p);
      }
    }

    final b = StringBuffer();
    b.writeln('Current local time: ${_clock().toIso8601String()}');
    b.writeln();

    if (genericTodos.isNotEmpty) {
      b.writeln('## Generic open to-dos');
      for (final t in genericTodos) {
        b.writeln('- ${t.text}');
      }
      b.writeln();
    }

    if (selected.isNotEmpty) {
      b.writeln('## Active projects');
      for (final p in selected) {
        _writeProjectSection(
          b,
          name: p.name,
          info: p,
          projectTodos: p.todos,
          maxStatusChars: _maxStatusChars,
          maxReadmeChars: _maxReadmeChars,
        );
      }
    }

    final recent = store.recentProactiveProposals(limit: 12);
    if (recent.isNotEmpty) {
      b.writeln('## Recently suggested tasks (avoid repeating launched or identical ones)');
      for (final r in recent) {
        final proj = r.project.isEmpty ? 'generic' : r.project;
        b.writeln('- [${r.status}] ($proj) ${r.title}');
      }
    }

    return b.toString().trim();
  }

  String? _buildProjectContext(String requested) {
    final canonical = _resolveCanonicalProject(requested);
    if (canonical == null) return null;
    final lower = canonical.toLowerCase();
    final info = projectsBoard(limit: 200).where((p) => p.name.toLowerCase() == lower).firstOrNull;
    final projectTodos = info != null && info.todos.isNotEmpty ? info.todos : todos.openForProject(canonical);

    final b = StringBuffer();
    b.writeln('Current local time: ${_clock().toIso8601String()}');
    b.writeln();
    b.writeln('## Target project');
    _writeProjectSection(
      b,
      name: canonical,
      info: info,
      projectTodos: projectTodos,
      maxStatusChars: _maxFocusedStatusChars,
      maxReadmeChars: _maxFocusedReadmeChars,
    );

    final recent = store
        .recentProactiveProposals(limit: 20)
        .where((r) => r.project.toLowerCase() == lower)
        .take(12)
        .toList(growable: false);
    if (recent.isNotEmpty) {
      b.writeln('## Recently suggested tasks for $canonical (avoid repeating launched or identical ones)');
      for (final r in recent) {
        b.writeln('- [${r.status}] (${r.project}) ${r.title}');
      }
    }

    return b.toString().trim();
  }

  void _writeProjectSection(
    StringBuffer b, {
    required String name,
    required ProjectInfo? info,
    required List<TodoItem> projectTodos,
    required int maxStatusChars,
    required int maxReadmeChars,
  }) {
    b.writeln('### $name');
    if (info != null) {
      if (info.status.trim().isNotEmpty) b.writeln('Status: ${info.status.trim()}');
      if (info.hasStats) b.writeln('Stats: ${info.stats!.trim()}');
      if (info.worker != null) {
        final w = info.worker!;
        final latest = w.latest;
        b.writeln(
          'Last worker: "${w.title}" (${w.status})${latest == null || latest.isEmpty ? '' : ' — $latest'}',
        );
      }
    }
    if (projectTodos.isNotEmpty) {
      b.writeln('Open to-dos:');
      for (final t in projectTodos) {
        b.writeln('- ${t.text}');
      }
    }
    final folder = projects.resolve(name);
    if (folder != null) {
      final statusDoc = _readExcerpt('$folder/STATUS.md', maxStatusChars);
      if (statusDoc != null) {
        b.writeln('STATUS.md:');
        b.writeln(statusDoc);
      }
      final mainDoc = Projects.mainDoc(folder);
      if (mainDoc != null && mainDoc.text.trim().isNotEmpty) {
        b.writeln('${mainDoc.name}:');
        b.writeln(_clip(mainDoc.text.trim(), maxReadmeChars));
      }
    }
    b.writeln();
  }

  static String? _readExcerpt(String path, int maxChars) {
    final f = File(path);
    if (!f.existsSync()) return null;
    try {
      final text = f.readAsStringSync().trim();
      if (text.isEmpty) return null;
      return _clip(text, maxChars);
    } catch (_) {
      return null;
    }
  }

  static String _clip(String text, int maxChars) =>
      text.length <= maxChars ? text : '${text.substring(0, maxChars - 1).trimRight()}…';

  static String _systemPrompt(String language, int maxSuggestions, {String? project}) {
    if (project != null && project.isNotEmpty) {
      return '''
You are Minerva's proactive task planner. Review ONLY the project "$project" (its STATUS.md, README.md, recent status, stats, and open to-dos) and recommend up to $maxSuggestions concrete, high-value tasks exclusively for "$project" that can be executed autonomously by a background worker right now.

Rules:
- Reply ONLY with a valid JSON array (no markdown fences, no commentary outside JSON).
- Return at most $maxSuggestions items, or [] if nothing genuinely worthwhile stands out.
- Every single task MUST belong strictly to "$project" with "project": "$project". Do NOT suggest generic tasks or tasks for any other project.
- Prefer actionable tasks with clear payoff: pending to-dos, documented next steps in STATUS.md/README.md, unfinished follow-ups, tests/fixes/audits, or high-impact improvements for "$project".
- Do NOT suggest destructive or irreversible external actions (sending emails/messages, payments, publishing without review) unless framed strictly as preparing a draft/audit.
- Do NOT repeat tasks already launched or identical to recent proposals.
- Write "title", "why" and "prompt" in $language.
- Schema of each object:
  - "title": short concise title (max 60 chars).
  - "project": MUST be exactly "$project".
  - "why": 1–2 concise lines explaining why this is worth doing next for "$project".
  - "prompt": complete, self-contained instructions ready to launch a background worker in "$project" (goal, context, constraints, and what done looks like).
''';
    }
    return '''
You are Minerva's proactive task planner. Review the user's active projects (STATUS.md, README.md, recent status) and open to-dos, and recommend up to $maxSuggestions concrete, high-value tasks that can be executed autonomously by a background worker right now.

Rules:
- Reply ONLY with a valid JSON array (no markdown fences, no commentary outside JSON).
- Return at most $maxSuggestions items, or [] if nothing genuinely worthwhile stands out.
- Prefer actionable tasks with clear payoff: pending to-dos, documented next steps in STATUS.md/README.md, unfinished follow-ups, tests/fixes/audits, or high-impact improvements.
- Do NOT suggest destructive or irreversible external actions (sending emails/messages, payments, publishing without review) unless framed strictly as preparing a draft/audit.
- Do NOT repeat tasks already launched or identical to recent proposals.
- Write "title", "why" and "prompt" in $language.
- Schema of each object:
  - "title": short concise title (max 60 chars).
  - "project": exact project folder name from the list, or "" if generic.
  - "why": 1–2 concise lines explaining why this is worth doing next.
  - "prompt": complete, self-contained instructions ready to launch a background worker (goal, context, constraints, and what done looks like).
''';
  }

  /// Formats a single proactive suggestion as concise Telegram Markdown.
  static String formatProposalMessage(ProactiveSuggestion s) {
    final b = StringBuffer()..writeln('💡 **${s.title}**');
    if (s.project.isNotEmpty) b.writeln('📁 `${s.project}`');
    b
      ..writeln()
      ..write(s.why);
    return b.toString().trim();
  }

  /// Inline keyboard markup with the launch button (`🚀 Lanzar` / `🚀 Launch`).
  static Map<String, dynamic> launchMarkup(int proposalId, {required String label}) => {
        'inline_keyboard': [
          [
            {'text': label, 'callback_data': '$launchPrefix$proposalId'},
          ],
        ],
      };

  /// Inline keyboard markup after launch (`✅ Lanzada` / `✅ Launched`).
  static Map<String, dynamic> launchedMarkup(int proposalId, {required String label}) => {
        'inline_keyboard': [
          [
            {'text': label, 'callback_data': '$donePrefix$proposalId'},
          ],
        ],
      };

  /// Parses up to [max] valid suggestions from [raw] LLM output, tolerating code fences or
  /// surrounding text and normalizing project names against [knownProjects].
  ///
  /// When [requiredProject] is non-empty, strictly keeps ONLY items targeting [requiredProject]
  /// (case-insensitive) and drops generic items or items targeting any other project.
  static List<ProactiveSuggestion> parseSuggestions(
    String raw, {
    required List<String> knownProjects,
    int max = 4,
    String? requiredProject,
  }) {
    final decoded = _decodeJsonArray(raw);
    if (decoded == null) return const [];

    final canonicalByLower = {for (final p in knownProjects) p.toLowerCase(): p};
    final requiredClean = requiredProject?.trim();
    final requiredLower =
        (requiredClean != null && requiredClean.isNotEmpty) ? requiredClean.toLowerCase() : null;
    final requiredCanonical =
        requiredLower == null ? null : (canonicalByLower[requiredLower] ?? requiredClean!);

    final out = <ProactiveSuggestion>[];
    final seenTitles = <String>{};

    for (final item in decoded) {
      if (out.length >= max) break;
      if (item is! Map) continue;
      final title = '${item['title'] ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
      final why = '${item['why'] ?? ''}'.trim();
      final prompt = '${item['prompt'] ?? ''}'.trim();
      if (title.isEmpty || why.isEmpty || prompt.isEmpty) continue;
      final rawProject = '${item['project'] ?? ''}'.trim();
      final String project;
      if (requiredLower != null) {
        if (rawProject.isEmpty || rawProject.toLowerCase() != requiredLower) continue;
        project = requiredCanonical!;
      } else {
        project = rawProject.isEmpty ? '' : (canonicalByLower[rawProject.toLowerCase()] ?? '');
      }
      if (!seenTitles.add(title.toLowerCase())) continue;
      out.add(ProactiveSuggestion(
        title: title.length > 80 ? '${title.substring(0, 79).trimRight()}…' : title,
        project: project,
        why: why,
        prompt: prompt,
      ));
    }
    return out;
  }

  static List<dynamic>? _decodeJsonArray(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    // Strip outer markdown fence if present.
    final fence = RegExp(r'^```(?:json)?\s*([\s\S]*?)\s*```$', multiLine: true).firstMatch(s);
    if (fence != null) s = fence.group(1)!.trim();

    List<dynamic>? tryDecode(String candidate) {
      try {
        final v = jsonDecode(candidate);
        if (v is List) return v;
        if (v is Map && v['tasks'] is List) return v['tasks'] as List;
        if (v is Map && v['suggestions'] is List) return v['suggestions'] as List;
      } catch (_) {}
      return null;
    }

    final direct = tryDecode(s);
    if (direct != null) return direct;

    final start = s.indexOf('[');
    final end = s.lastIndexOf(']');
    if (start >= 0 && end > start) {
      return tryDecode(s.substring(start, end + 1));
    }
    return null;
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _generating.dispose();
    _generatingProject.dispose();
  }
}
