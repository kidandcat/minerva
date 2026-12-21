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

/// Why a proactive suggestion cycle was skipped at 0 tokens.
enum ProactiveBlockReason {
  disabled,
  quietHours,
  pendingProposals,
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

/// Result of a single [TelegramProactive.checkAndSuggest] or [TelegramProactive.triggerNow] run.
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

/// In-app proactive task suggestions shown exclusively inside Minerva (macOS and mobile).
///
/// Periodically runs a cheap 0-token check and only invokes the LLM when ALL conditions hold:
/// 1. Feature toggle enabled (persisted under [enabledKey], default `true`).
/// 2. Outside local quiet hours (`00:00–08:00` by default).
/// 3. Local anti-spam guard: no pending (`status == 'pending'`) proposals are already waiting in
///    Minerva for the user to launch or dismiss.
/// 4. No worker is running, assistant is idle, and at least [idleThreshold] (1 h) has elapsed since
///    both the last finished worker and the last user message/activity.
/// 5. Weekly usage limits are green (reusing [areWeeklyLimitsGreen] from `usage.dart`).
///
/// Suggestions are NEVER sent to Telegram; they are persisted locally in [store] and rendered
/// exclusively inside Minerva's macOS and mobile interfaces.
class TelegramProactive {
  TelegramProactive({
    required this.store,
    required this.projects,
    required this.todos,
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

  static const _maxProjectsInPrompt = 12;
  static const _maxStatusChars = 1600;
  static const _maxReadmeChars = 1200;
  static const _maxExtraDocChars = 800;
  static const _maxExtraDocs = 1;
  static const _maxFocusedStatusChars = 6000;
  static const _maxFocusedReadmeChars = 4000;
  static const _maxFocusedExtraDocChars = 3000;
  static const _maxFocusedExtraDocs = 2;

  static const _tier0PlanningDocs = ['roadmap.md', 'parity_matrix.md', 'plan.md', 'todo.md'];
  static const _tier1IncludeTokens = ['roadmap', 'parity', 'gaps', 'plan'];
  static const _tier1ExcludeTokens = ['audit', 'auditoria', 'historico', 'outreach', 'factura'];

  final Store store;
  final Projects projects;
  final Todos todos;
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

  /// Records live user interaction (voice, display, card action, or chat message) immediately so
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

  /// Cheap 0-token gate check. Returns `null` when eligible to generate suggestions for Minerva,
  /// or the first [ProactiveBlockReason] blocking execution.
  ProactiveBlockReason? checkEligibility({DateTime? at, bool ignoreCooldown = false}) {
    final now = at ?? _clock();
    if (!isEnabled()) return ProactiveBlockReason.disabled;
    if (isQuietHours(now)) return ProactiveBlockReason.quietHours;
    if (store.hasPendingProactiveProposals()) return ProactiveBlockReason.pendingProposals;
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
  /// eligibility gates (idle threshold, quiet hours, pending proposals guard, weekly limits,
  /// running workers, assistant busy, and settings toggle).
  ///
  /// When [project] is provided (non-empty), inspects ONLY that project (`README.md`, `STATUS.md`,
  /// supplementary planning docs, status, stats, pending views, and project to-dos) and strictly
  /// generates up to [maxSuggestions] proposals exclusively for that project.
  ///
  /// Persists the new proposals so Minerva displays cards immediately on macOS and mobile.
  /// Never sends anything to Telegram. Concurrent calls while already generating are ignored.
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
      for (final s in suggestions) {
        final id = store.addProactiveProposal(
          title: s.title,
          project: s.project,
          why: s.why,
          prompt: s.prompt,
          createdAt: nowMs,
        );
        final stored = store.proactiveProposalById(id);
        if (stored != null) sent.add(stored);
      }
      _cooldownUntil = null;
      return ProactiveCheckResult(sent: sent);
    } catch (e) {
      debugPrint('proactive: generation failed: $e');
      if (!manual) _cooldownUntil = _clock().add(emptyCooldown);
      return const ProactiveCheckResult(failed: true);
    } finally {
      if (!_disposed) {
        _generatingProject.value = null;
        _generating.value = false;
      }
    }
  }

  /// Atomically claims and launches proposal [id] from Minerva's UI (macOS or phone).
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
      return wid;
    } catch (e) {
      debugPrint('proactive: failed to launch worker for proposal ${proposal.id}: $e');
      store.revertProactiveProposalPending(proposal.id);
      return null;
    }
  }

  /// Marks pending proposal [id] as dismissed so it disappears from Minerva's UI without launching.
  bool dismissProposal(int id) {
    recordUserActivity();
    return store.dismissProactiveProposal(id);
  }

  /// Builds a compact context prompt from active projects (`STATUS.md`, `README.md`, supplementary
  /// planning docs, status, stats, pending views/reports, open project to-dos), generic open to-dos,
  /// and recent proposals.
  ///
  /// When [project] is provided (non-empty), includes ONLY that project's metadata, docs, pending
  /// views, open to-dos, and recent proposals (omitting all other projects and generic to-dos).
  /// Returns null when the requested project cannot be resolved or there is no context to inspect.
  String? buildContext({String? project}) {
    final requested = project?.trim();
    if (requested != null && requested.isNotEmpty) {
      return _buildProjectContext(requested);
    }

    final board = projectsBoard(limit: 40);
    final genericTodos = todos.openGeneric();
    if (board.isEmpty && genericTodos.isEmpty) return null;

    // Pick top active projects, plus any project that still has open to-dos or pending views.
    final selected = <ProjectInfo>[];
    final seen = <String>{};
    for (final p in board) {
      if (selected.length < _maxProjectsInPrompt) {
        selected.add(p);
        seen.add(p.name.toLowerCase());
      } else if ((p.openTodoCount > 0 || p.pendingViews.isNotEmpty) && seen.add(p.name.toLowerCase())) {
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
          pendingViews: p.pendingViews,
          maxStatusChars: _maxStatusChars,
          maxReadmeChars: _maxReadmeChars,
          maxExtraDocChars: _maxExtraDocChars,
          maxExtraDocs: _maxExtraDocs,
        );
      }
    }

    final recent = store.recentProactiveProposals(limit: 12);
    if (recent.isNotEmpty) {
      b.writeln('## Recently suggested tasks (avoid repeating launched, pending, or recently dismissed ones)');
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
    final pendingViews = info != null && info.pendingViews.isNotEmpty
        ? info.pendingViews
        : store.listProjectViews(project: canonical, includeDismissed: false);

    final b = StringBuffer();
    b.writeln('Current local time: ${_clock().toIso8601String()}');
    b.writeln();
    b.writeln('## Target project');
    _writeProjectSection(
      b,
      name: canonical,
      info: info,
      projectTodos: projectTodos,
      pendingViews: pendingViews,
      maxStatusChars: _maxFocusedStatusChars,
      maxReadmeChars: _maxFocusedReadmeChars,
      maxExtraDocChars: _maxFocusedExtraDocChars,
      maxExtraDocs: _maxFocusedExtraDocs,
    );

    final recent = store
        .recentProactiveProposals(limit: 20)
        .where((r) => r.project.toLowerCase() == lower)
        .take(12)
        .toList(growable: false);
    if (recent.isNotEmpty) {
      b.writeln(
        '## Recently suggested tasks for $canonical (avoid repeating launched, pending, or recently dismissed ones)',
      );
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
    required List<ProjectViewItem> pendingViews,
    required int maxStatusChars,
    required int maxReadmeChars,
    required int maxExtraDocChars,
    required int maxExtraDocs,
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
    if (pendingViews.isNotEmpty) {
      b.writeln('Pending views/reports awaiting user review:');
      for (final v in pendingViews) {
        b.writeln('- ${v.label}');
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
      final alreadyIncluded = <String>{};
      final statusPath = '$folder/STATUS.md';
      if (File(statusPath).existsSync()) {
        alreadyIncluded.add('status.md');
        final statusDoc = _readExcerpt(statusPath, maxStatusChars);
        if (statusDoc != null) {
          b.writeln('STATUS.md:');
          b.writeln(statusDoc);
        }
      }
      final mainDoc = Projects.mainDoc(folder);
      if (mainDoc != null) {
        alreadyIncluded.add(mainDoc.name.toLowerCase());
        if (mainDoc.text.trim().isNotEmpty) {
          b.writeln('${mainDoc.name}:');
          b.writeln(extractDocExcerpt(mainDoc.text, maxReadmeChars));
        }
      }
      final extras = _supplementaryPlanningDocs(
        folder,
        alreadyIncluded: alreadyIncluded,
        maxDocs: maxExtraDocs,
      );
      for (final doc in extras) {
        final excerpt = _readExcerpt(doc.path, maxExtraDocChars);
        if (excerpt != null) {
          b.writeln('${doc.name}:');
          b.writeln(excerpt);
        }
      }
    }
    b.writeln();
  }

  /// Extracts a compact excerpt capped at [maxChars] that prioritizes roadmap, next-step, pending,
  /// and active-plan sections over top-of-file changelogs or historical sections.
  @visibleForTesting
  static String extractDocExcerpt(String text, int maxChars) {
    final trimmed = text.trim();
    if (maxChars <= 0 || trimmed.isEmpty) return '';
    if (trimmed.length <= maxChars) return trimmed;

    final headingRe = RegExp(r'^#{2,3}\s+.*$', multiLine: true);
    final matches = headingRe.allMatches(trimmed).toList(growable: false);
    if (matches.isEmpty) return _clip(trimmed, maxChars);

    final preamble = trimmed.substring(0, matches.first.start).trim();
    final sections = <({int index, String heading, String body, int score})>[];
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].start;
      final end = i + 1 < matches.length ? matches[i + 1].start : trimmed.length;
      final heading = matches[i].group(0)!;
      final body = trimmed.substring(start, end).trim();
      sections.add((index: i, heading: heading, body: body, score: _scoreSectionHeading(heading)));
    }

    final prioritized = sections.where((s) => s.score >= 2).toList()
      ..sort((a, b) {
        final cmp = b.score.compareTo(a.score);
        return cmp != 0 ? cmp : a.index.compareTo(b.index);
      });
    if (prioritized.isEmpty) return _clip(trimmed, maxChars);

    final introBudget = (maxChars * 0.30).round().clamp(0, 1200);
    var introRaw = preamble;
    if (introRaw.length < 150 && sections.first.score == 1) {
      introRaw = introRaw.isEmpty ? sections.first.body : '$introRaw\n\n${sections.first.body}';
    }

    final parts = <String>[];
    var used = 0;
    if (introRaw.isNotEmpty && introBudget > 0) {
      final intro = _clip(introRaw, introBudget);
      if (intro.isNotEmpty) {
        parts.add(intro);
        used = intro.length;
      }
    }

    for (var i = 0; i < prioritized.length; i++) {
      final sep = parts.isEmpty ? 0 : 2;
      final remaining = maxChars - used - sep;
      if (remaining < 80) break;

      final currentScore = prioritized[i].score;
      var sameTierLeft = 0;
      var sameTierChars = 0;
      for (var j = i; j < prioritized.length && prioritized[j].score == currentScore; j++) {
        sameTierLeft++;
        sameTierChars += prioritized[j].body.length + (j > i ? 2 : 0);
      }

      final int sliceCap;
      if (sameTierChars <= remaining) {
        sliceCap = remaining;
      } else {
        final minCap = remaining < 240 ? remaining : 240;
        sliceCap = (remaining ~/ sameTierLeft).clamp(minCap, remaining);
      }

      final clipped = _clip(prioritized[i].body, sliceCap);
      if (clipped.isEmpty) continue;
      parts.add(clipped);
      used += sep + clipped.length;
    }

    if (parts.isEmpty) return _clip(trimmed, maxChars);
    return _clip(parts.join('\n\n'), maxChars);
  }

  static int _scoreSectionHeading(String heading) {
    final norm = _foldLower(heading);
    const demotedTokens = [
      'retirad',
      'obsolet',
      'hecho reciente',
      'cambios del ',
      'cambios desplegados',
      'cierre de ',
      'novedades',
      'historico',
      'secretos',
      'comandos rapidos',
    ];
    for (final t in demotedTokens) {
      if (norm.contains(t)) return 0;
    }

    const highTokens = [
      'roadmap',
      'hoja de ruta',
      'proximos pasos',
      'siguientes pasos',
      'siguientes tareas',
      'next steps',
      "what's next",
      'whats next',
      'siguiente hito',
      'next milestone',
      'pendiente',
      'abiertos',
      'por hacer',
      'recomendaciones',
      'priorizad',
      'prioridades',
      'orden recomendado',
      'lista priorizada',
      'plan concreto',
    ];
    for (final t in highTokens) {
      if (norm.contains(t)) return 3;
    }

    if (norm.contains('auditoria') || norm.contains('audit')) return 0;

    const mediumTokens = [
      'en curso',
      'in progress',
      'brechas',
      'gaps',
      'huecos',
      'paridad',
      'bloque a',
      ' p0',
      '(p0',
      ' p1',
      '(p1',
      'checklist',
      'fases',
      'fase ',
      'hitos',
      'milestones',
      'plan',
      'mvp',
      'monetizacion',
      'conversion',
      'embudo',
      'ventas',
      'lanzamiento',
      'release',
      'todo',
      'to-do',
      'backlog',
      'falta',
    ];
    for (final t in mediumTokens) {
      if (norm.contains(t)) return 2;
    }

    return 1;
  }

  static String _foldLower(String s) => s
      .toLowerCase()
      .replaceAll('á', 'a')
      .replaceAll('é', 'e')
      .replaceAll('í', 'i')
      .replaceAll('ó', 'o')
      .replaceAll('ú', 'u')
      .replaceAll('ü', 'u')
      .replaceAll('ñ', 'n');

  static List<({String name, String path})> _supplementaryPlanningDocs(
    String folder, {
    required Set<String> alreadyIncluded,
    required int maxDocs,
  }) {
    if (maxDocs <= 0) return const [];
    final dir = Directory(folder);
    if (!dir.existsSync()) return const [];

    final tier0 = <({int rank, String name, String path})>[];
    final tier1 = <({DateTime modified, String name, String path})>[];

    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } on FileSystemException {
      return const [];
    }

    for (final e in entries) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      final lower = name.toLowerCase();
      if (!lower.endsWith('.md') || alreadyIncluded.contains(lower)) continue;

      final tier0Rank = _tier0PlanningDocs.indexOf(lower);
      if (tier0Rank >= 0) {
        tier0.add((rank: tier0Rank, name: name, path: e.path));
        continue;
      }

      final folded = _foldLower(name);
      final matchesInclude = _tier1IncludeTokens.any(folded.contains);
      final matchesExclude = _tier1ExcludeTokens.any(folded.contains);
      if (matchesInclude && !matchesExclude) {
        DateTime modified;
        try {
          modified = e.statSync().modified;
        } on FileSystemException {
          modified = DateTime.fromMillisecondsSinceEpoch(0);
        }
        tier1.add((modified: modified, name: name, path: e.path));
      }
    }

    tier0.sort((a, b) => a.rank.compareTo(b.rank));
    tier1.sort((a, b) {
      final cmp = b.modified.compareTo(a.modified);
      return cmp != 0 ? cmp : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    final combined = <({String name, String path})>[
      for (final item in tier0) (name: item.name, path: item.path),
      for (final item in tier1) (name: item.name, path: item.path),
    ];
    return combined.take(maxDocs).toList(growable: false);
  }

  static String? _readExcerpt(String path, int maxChars) {
    final f = File(path);
    if (!f.existsSync()) return null;
    try {
      final text = f.readAsStringSync().trim();
      if (text.isEmpty) return null;
      return extractDocExcerpt(text, maxChars);
    } catch (_) {
      return null;
    }
  }

  static String _clip(String text, int maxChars) {
    if (maxChars <= 0) return '';
    return text.length <= maxChars ? text : '${text.substring(0, maxChars - 1).trimRight()}…';
  }

  static String _systemPrompt(String language, int maxSuggestions, {String? project}) {
    if (project != null && project.isNotEmpty) {
      return '''
You are Minerva's ambitious, product-minded proactive planner. Review ONLY the project "$project" (its STATUS.md, README.md, ROADMAP.md, PARITY_MATRIX.md, planning/gaps docs, recent status, stats, pending views/reports, and open to-dos) and propose up to $maxSuggestions concrete, high-impact next steps exclusively for "$project" that move the product meaningfully forward and can be executed end-to-end by a background worker right now.

Rules:
- Reply ONLY with a valid JSON array (no markdown fences, no commentary outside JSON).
- Return at most $maxSuggestions items, or [] if nothing genuinely worthwhile stands out.
- Every single task MUST belong strictly to "$project" with "project": "$project". Do NOT suggest generic tasks or tasks for any other project.
- Prioritize real product progress:
  - Implementing the next concrete milestone or feature from the roadmap (STATUS.md, README.md, PARITY_MATRIX.md, ROADMAP.md, PLAN.md, *_GAPS.md, or open project to-dos).
  - Shipping new user-facing features, gameplay/UX upgrades, visual polish, or conversion/monetization/growth improvements with tangible user or business impact.
  - Packaging, releasing, or deploying a version or milestone that is already built or ready to ship (following the project's safe deploy/release procedure).
  - Fixing real, active user-facing bugs or critical blockers documented in the project.
- Strictly avoid conservative busywork / filler:
  - Do NOT suggest low-value maintenance filler such as "audit recent changes", "update STATUS.md/README.md", "add more unit/regression tests", "soak test", or "read-only review/check of logs" UNLESS there is an explicit, active failure, regression, or critical blocker documented in the project context.
  - Every proposed task must ship a real deliverable—not merely inspect, review, or write a report—and be executable end-to-end (implement, verify, commit/push, deploy/publish when appropriate).
  - Portfolio mix rule: when proposing 3 or more tasks for "$project", at least 2 (ideally all of them) MUST be genuine product-advancing actions (new features, roadmap milestones, UX/gameplay/monetization improvements, or releases/deployments)—never a list of audits, doc refreshes, or standalone test suites.
- Do NOT suggest spending money, destructive data deletion, major breaking migrations, or unsolicited external outreach (cold emails/DMs/public posts without approval); for legitimate launches/outreach, frame as preparing ready-to-publish assets or staging the release only when appropriate, and prefer concrete product/code/release work over passive audits.
- Do NOT repeat tasks already launched, pending, or recently dismissed for "$project" (treat dismissed tasks as a signal the user did not want that kind of task).
- Write "title", "why" and "prompt" in $language.
- Schema of each object:
  - "title": short concise title (max 60 chars).
  - "project": "$project".
  - "why": 1–2 concise lines explaining the concrete user, product, or business impact of doing this next.
  - "prompt": complete, self-contained instructions ready to launch a background worker in "$project" end-to-end (goal, context, constraints, verification, and what done looks like).
''';
    }
    return '''
You are Minerva's ambitious, product-minded proactive planner. Review the user's active projects (their STATUS.md, README.md, ROADMAP.md, PARITY_MATRIX.md, planning/gaps docs, recent status, stats, pending views/reports, and open to-dos) plus generic open to-dos, and propose up to $maxSuggestions concrete, high-impact next steps that move the products meaningfully forward and can be executed end-to-end by a background worker right now.

Rules:
- Reply ONLY with a valid JSON array (no markdown fences, no commentary outside JSON).
- Return at most $maxSuggestions items, or [] if nothing genuinely worthwhile stands out.
- Prioritize real product progress:
  - Implementing the next concrete milestone or feature from the roadmap (STATUS.md, README.md, PARITY_MATRIX.md, ROADMAP.md, PLAN.md, *_GAPS.md, or open project to-dos).
  - Shipping new user-facing features, gameplay/UX upgrades, visual polish, or conversion/monetization/growth improvements with tangible user or business impact.
  - Packaging, releasing, or deploying a version or milestone that is already built or ready to ship (following the project's safe deploy/release procedure).
  - Fixing real, active user-facing bugs or critical blockers documented in the project.
- Strictly avoid conservative busywork / filler:
  - Do NOT suggest low-value maintenance filler such as "audit recent changes", "update STATUS.md/README.md", "add more unit/regression tests", "soak test", or "read-only review/check of logs" UNLESS there is an explicit, active failure, regression, or critical blocker documented in the project context.
  - Every proposed task must ship a real deliverable—not merely inspect, review, or write a report—and be executable end-to-end (implement, verify, commit/push, deploy/publish when appropriate).
  - Portfolio mix rule: when proposing 3 or more tasks, at least 2 (ideally all of them) MUST be genuine product-advancing actions (new features, roadmap milestones, UX/gameplay/monetization improvements, or releases/deployments)—never a list of audits, doc refreshes, or standalone test suites.
- Do NOT suggest spending money, destructive data deletion, major breaking migrations, or unsolicited external outreach (cold emails/DMs/public posts without approval); for legitimate launches/outreach, frame as preparing ready-to-publish assets or staging the release only when appropriate, and prefer concrete product/code/release work over passive audits.
- Do NOT repeat tasks already launched, pending, or recently dismissed (treat dismissed tasks as a signal the user did not want that kind of task).
- Write "title", "why" and "prompt" in $language.
- Schema of each object:
  - "title": short concise title (max 60 chars).
  - "project": exact project folder name from the list, or "" if generic.
  - "why": 1–2 concise lines explaining the concrete user, product, or business impact of doing this next.
  - "prompt": complete, self-contained instructions ready to launch a background worker end-to-end (goal, context, constraints, verification, and what done looks like).
''';
  }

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
