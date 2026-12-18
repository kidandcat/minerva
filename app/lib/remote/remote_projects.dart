import 'dart:async';

import 'package:flutter/material.dart';

import '../app/main_view.dart';
import '../app/proactive_proposals_panel.dart';
import '../app/projects_panel.dart';
import '../app/workers_panel.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../store/store.dart';
import 'remote_assistant.dart';
import 'sent_projects.dart';

/// The desktop's projects and workers on the phone, as the board around its orb shows them but in
/// one scrolling list: what is in progress (a worker running in a project, or an ad-hoc one) on
/// top, then the ad-hoc workers that finished recently, then the other projects, most recently
/// active first. The desktop sends the board ([SentProjects]) while the phone is connected.
class RemoteProjectsPage extends StatefulWidget {
  const RemoteProjectsPage({super.key, required this.assistant, this.title});

  final RemoteAssistant assistant;
  final String? title;

  /// The marker over the in-progress section.
  static const inProgressKey = ValueKey('projects-in-progress');
  static const proactiveSectionKey = ValueKey('projects-proactive-proposals');

  @override
  State<RemoteProjectsPage> createState() => _RemoteProjectsPageState();
}

class _RemoteProjectsPageState extends State<RemoteProjectsPage> {
  final _expansion = ProjectCardExpansion();

  /// Running workers' times go on.
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (widget.assistant.projects.runningCount > 0) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _expansion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final a = widget.assistant;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title == null ? l.projectsPage : '${l.projectsPage} · ${widget.title}'),
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        actions: [
          ListenableBuilder(
            listenable: a,
            builder: (context, _) => a.ready ? ProactiveTriggerButton(assistant: a) : const SizedBox.shrink(),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([a, a.projects, a.pendingProposals, a.generatingProactive, a.generatingProactiveProject]),
        builder: (context, _) {
          final t = Theme.of(context).textTheme;
          final b = a.projects;
          final now = DateTime.now();
          final proactiveGenerating = a.generatingProactive.value;
          final proactiveProject = a.generatingProactiveProject.value;
          final proactiveBusy = !a.ready || proactiveGenerating;
          bool isGeneratingProject(String name) =>
              proactiveGenerating &&
              proactiveProject != null &&
              proactiveProject.toLowerCase() == name.toLowerCase();
          final note = !a.ready ? a.linkNote : (!b.known ? l.projectsUnknown : '');
          final runningProjects = ProjectsPanel.expand(b.runningProjects);
          final runningAdHoc = b.runningAdHoc;
          final finishedAdHoc = b.finishedAdHoc;
          final idle = b.idleProjects;
          final genericTodos = b.genericTodos;
          final proposals = a.pendingProposals.value.where((p) => p.isPending).toList(growable: false);
          final empty = b.known && b.projects.isEmpty && b.adHoc.isEmpty && genericTodos.isEmpty && proposals.isEmpty;
          Widget gap(Widget child) => Padding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 8), child: child);
          void openView(ProjectViewItem view) {
            unawaited(a.openProjectView(view.id));
            Navigator.of(context).maybePop();
          }
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              if (note.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Text(note, style: t.bodySmall?.copyWith(color: kAccent)),
                ),
              if (empty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(l.projectsNone, textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: Colors.white54)),
                ),
              if (proposals.isNotEmpty) ...[
                _Section(
                  l.proactiveSectionTitle,
                  key: RemoteProjectsPage.proactiveSectionKey,
                  count: proposals.length,
                ),
                for (final prop in proposals)
                  gap(ProactiveProposalCard(
                    key: ProactiveProposalCard.cardKey(prop.id),
                    proposal: prop,
                    expansion: _expansion,
                    onLaunch: () => a.launchProactiveProposal(prop.id),
                    onDismiss: () => a.dismissProactiveProposal(prop.id),
                  )),
              ],
              if (runningProjects.isNotEmpty || runningAdHoc.isNotEmpty) ...[
                _Section(
                  l.projectsInProgress,
                  key: RemoteProjectsPage.inProgressKey,
                  count: b.runningCount,
                  color: kPresenceWorkerAccent,
                  live: true,
                ),
                for (final p in runningProjects)
                  gap(ProjectCard(
                    key: ValueKey(
                      p.runningWorkers.isNotEmpty
                          ? 'p:${p.name}:${p.runningWorkers.first.id}'
                          : (p.worker != null ? 'p:${p.name}:${p.worker!.id}' : 'p:${p.name}'),
                    ),
                    project: p,
                    density: ProjectDensity.full,
                    now: now,
                    expansion: _expansion,
                    onOpenView: openView,
                    onDismissView: (view) => a.dismissProjectView(view.id),
                    onTriggerProactive: () => unawaited(a.triggerProactiveNow(project: p.name)),
                    proactiveGenerating: isGeneratingProject(p.name),
                    proactiveBusy: proactiveBusy,
                  )),
                for (final w in runningAdHoc)
                  gap(AdHocWorkerCard(
                    key: ValueKey('w:${w.id}'),
                    worker: w,
                    density: AdHocWorkerDensity.detailed,
                    now: now,
                    expansion: _expansion,
                  )),
              ],
              if (finishedAdHoc.isNotEmpty) ...[
                _Section(l.projectsRecentWorkers),
                for (final w in finishedAdHoc)
                  gap(AdHocWorkerCard(
                    key: ValueKey('w:${w.id}'),
                    worker: w,
                    density: AdHocWorkerDensity.detailed,
                    now: now,
                    expansion: _expansion,
                  )),
              ],
              if (genericTodos.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                  child: GenericTodosCard(
                    key: GenericTodosCard.cardKey,
                    todos: genericTodos,
                    density: ProjectDensity.full,
                    maxCollapsedItems: null,
                    expansion: _expansion,
                    onToggleTodo: (todo) => a.setTodoDone(todo.id, done: true),
                  ),
                ),
              if (idle.isNotEmpty) ...[
                _Section(l.projectsAll, count: idle.length),
                for (final p in idle)
                  gap(ProjectCard(
                    key: ValueKey('p:${p.name}'),
                    project: p,
                    density: ProjectDensity.full,
                    statusMaxLines: ProjectCard.collapsedMaxLines,
                    now: now,
                    expansion: _expansion,
                    onOpenView: openView,
                    onDismissView: (view) => a.dismissProjectView(view.id),
                    onTriggerProactive: () => unawaited(a.triggerProactiveNow(project: p.name)),
                    proactiveGenerating: isGeneratingProject(p.name),
                    proactiveBusy: proactiveBusy,
                  )),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title, {super.key, this.count, this.color = kAccent, this.live = false});

  final String title;
  final int? count;
  final Color color;

  /// A lit dot before the title: something runs now.
  final bool live;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelMedium?.copyWith(color: color, letterSpacing: 1.2);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Row(
        children: [
          if (live) ...[
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 6)],
              ),
            ),
            const SizedBox(width: 8),
          ],
          Text(title.toUpperCase(), style: style),
          if (count != null) ...[
            const SizedBox(width: 8),
            Text('$count', style: style?.copyWith(color: color.withValues(alpha: 0.6))),
          ],
        ],
      ),
    );
  }
}
