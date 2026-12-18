import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../store/store.dart';
import 'assistant_ui.dart';
import 'main_view.dart';

/// Status bar lightbulb button that triggers on-demand proactive task suggestion generation,
/// showing a subtle spinner ring around the icon while generating and ignoring duplicate clicks.
class ProactiveTriggerButton extends StatelessWidget {
  const ProactiveTriggerButton({super.key, required this.assistant});

  static const buttonKey = ValueKey('proactive-trigger-button');
  static const spinnerKey = ValueKey('proactive-trigger-spinner');

  final AssistantUi assistant;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: assistant.generatingProactive,
        builder: (context, generating, _) {
          final l = AppLocalizations.of(context);
          final enabled = assistant.ready && !generating;
          return ExcludeFocus(
            child: IconButton(
              key: buttonKey,
              tooltip: generating ? l.proactiveTriggerGenerating : l.proactiveTriggerTooltip,
              onPressed: enabled ? () => unawaited(assistant.triggerProactiveNow()) : null,
              icon: generating
                  ? const SizedBox.square(
                      dimension: 24,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox.square(
                            dimension: 22,
                            child: CircularProgressIndicator(
                              key: spinnerKey,
                              strokeWidth: 1.8,
                              color: kAccent,
                            ),
                          ),
                          Icon(
                            Icons.tips_and_updates_outlined,
                            size: 13,
                            color: kAccent,
                          ),
                        ],
                      ),
                    )
                  : const Icon(
                      Icons.tips_and_updates_outlined,
                      color: kAccent,
                    ),
            ),
          );
        },
      );
}

/// How [ProactiveProposalsOverlay] arranges pending cards around the centered orb.
enum ProactiveTrayMode {
  /// Narrow/phone viewport: vertically scrollable stack of cards below the orb.
  bottomColumn,

  /// All pending cards fit in a single centered row below the orb.
  bottomRow,

  /// Balanced across two centered rows (above and below the orb) when top room is free.
  splitTopBottom,

  /// Horizontally scrollable row below the orb (e.g. when ad-hoc workers occupy the top band).
  bottomScrollRow,
}

/// Computed placement for up to 4 proactive proposal cards inside [MainView]'s center area.
class ProactiveTrayPlan {
  const ProactiveTrayPlan({
    required this.mode,
    required this.topCount,
    required this.bottomCount,
    required this.topCardWidth,
    required this.bottomCardWidth,
  });

  final ProactiveTrayMode mode;
  final int topCount;
  final int bottomCount;
  final double topCardWidth;
  final double bottomCardWidth;

  static const minCardWidth = 210.0;
  static const maxCardWidth = 320.0;
  static const scrollCardWidth = 260.0;
  static const gap = 10.0;
  static const horizontalMargin = 12.0;
  static const minSplitBandHeight = 108.0;

  static double _rowCardWidth(double usableWidth, int count) {
    if (count <= 0) return minCardWidth;
    final raw = (usableWidth - (count - 1) * gap) / count;
    if (raw < minCardWidth) return math.max(120.0, raw);
    return raw.clamp(minCardWidth, maxCardWidth).toDouble();
  }

  /// Plans card placement for [count] proposals in [screen] given [orb], [sideInset], and
  /// whether the area above the orb is reserved ([topOccupied]).
  factory ProactiveTrayPlan.compute({
    required int count,
    required Size screen,
    required OrbLayout orb,
    required double sideInset,
    required bool topOccupied,
  }) {
    final centerWidth = math.max(0.0, screen.width - 2 * sideInset);
    final usableW = math.max(0.0, centerWidth - 2 * horizontalMargin);

    if (centerWidth < 436) {
      return ProactiveTrayPlan(
        mode: ProactiveTrayMode.bottomColumn,
        topCount: 0,
        bottomCount: count,
        topCardWidth: 0,
        bottomCardWidth: math.min(usableW, 400.0),
      );
    }

    final maxPerRow = ((usableW + gap) / (minCardWidth + gap)).floor().clamp(1, 4);
    if (count <= maxPerRow) {
      return ProactiveTrayPlan(
        mode: ProactiveTrayMode.bottomRow,
        topCount: 0,
        bottomCount: count,
        topCardWidth: 0,
        bottomCardWidth: _rowCardWidth(usableW, count),
      );
    }

    if (!topOccupied && orb.topRoom >= minSplitBandHeight && count <= 2 * maxPerRow) {
      final topCount = count ~/ 2;
      final bottomCount = count - topCount;
      return ProactiveTrayPlan(
        mode: ProactiveTrayMode.splitTopBottom,
        topCount: topCount,
        bottomCount: bottomCount,
        topCardWidth: _rowCardWidth(usableW, topCount),
        bottomCardWidth: _rowCardWidth(usableW, bottomCount),
      );
    }

    return ProactiveTrayPlan(
      mode: ProactiveTrayMode.bottomScrollRow,
      topCount: 0,
      bottomCount: count,
      topCardWidth: 0,
      bottomCardWidth: math.min(scrollCardWidth, usableW),
    );
  }
}

/// Centered tray showing up to 4 pending proactive task proposals around/below the idle orb
/// without overlapping the side project columns or the orb click target.
class ProactiveProposalsOverlay extends StatelessWidget {
  const ProactiveProposalsOverlay({
    super.key,
    required this.proposals,
    required this.screen,
    required this.orbLayout,
    required this.sideInset,
    required this.onLaunch,
    required this.onDismiss,
    this.topOccupied = false,
  });

  static const maxVisible = 4;
  static const trayKey = ValueKey('proactive-proposals-tray');

  final ValueListenable<List<ProactiveProposal>> proposals;
  final Size screen;
  final OrbLayout orbLayout;
  final double sideInset;
  final bool topOccupied;
  final Future<void> Function(int id) onLaunch;
  final void Function(int id) onDismiss;

  Widget _buildCard(ProactiveProposal proposal, double width) => SizedBox(
        width: width,
        child: ProactiveProposalCard(
          key: ProactiveProposalCard.cardKey(proposal.id),
          proposal: proposal,
          onLaunch: () => onLaunch(proposal.id),
          onDismiss: () => onDismiss(proposal.id),
        ),
      );

  Widget _buildRow(List<ProactiveProposal> items, double cardWidth) => Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (i, p) in items.indexed) ...[
            if (i > 0) const SizedBox(width: ProactiveTrayPlan.gap),
            _buildCard(p, cardWidth),
          ],
        ],
      );

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<ProactiveProposal>>(
        valueListenable: proposals,
        builder: (context, raw, _) {
          final items = raw.where((p) => p.isPending).take(maxVisible).toList(growable: false);
          if (items.isEmpty || orbLayout.topRoom < 56) return const SizedBox.shrink();

          final plan = ProactiveTrayPlan.compute(
            count: items.length,
            screen: screen,
            orb: orbLayout,
            sideInset: sideInset,
            topOccupied: topOccupied,
          );
          final bandHeight = orbLayout.topRoom;
          final maxBandInnerH = math.max(0.0, bandHeight - 18);

          final topItems = items.take(plan.topCount).toList(growable: false);
          final bottomItems = items.skip(plan.topCount).toList(growable: false);

          Widget bottomContent() => switch (plan.mode) {
                ProactiveTrayMode.bottomColumn => SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final (i, p) in bottomItems.indexed) ...[
                          if (i > 0) const SizedBox(height: 8),
                          _buildCard(p, plan.bottomCardWidth),
                        ],
                      ],
                    ),
                  ),
                ProactiveTrayMode.bottomScrollRow => SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: _buildRow(bottomItems, plan.bottomCardWidth),
                  ),
                ProactiveTrayMode.bottomRow || ProactiveTrayMode.splitTopBottom => SingleChildScrollView(
                    child: _buildRow(bottomItems, plan.bottomCardWidth),
                  ),
              };

          return KeyedSubtree(
            key: trayKey,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (topItems.isNotEmpty)
                  Positioned(
                    top: 0,
                    left: sideInset,
                    right: sideInset,
                    height: bandHeight,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          ProactiveTrayPlan.horizontalMargin,
                          12,
                          ProactiveTrayPlan.horizontalMargin,
                          6,
                        ),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: maxBandInnerH),
                          child: SingleChildScrollView(
                            child: _buildRow(topItems, plan.topCardWidth),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (bottomItems.isNotEmpty)
                  Positioned(
                    bottom: 0,
                    left: sideInset,
                    right: sideInset,
                    height: bandHeight,
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          ProactiveTrayPlan.horizontalMargin,
                          6,
                          ProactiveTrayPlan.horizontalMargin,
                          12,
                        ),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: maxBandInnerH),
                          child: bottomContent(),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );
}

/// A single proactive suggestion card styled like [ProjectCard]: project label, concise title,
/// 1–2 line reason, and direct Launch + Dismiss (`×`) buttons.
class ProactiveProposalCard extends StatefulWidget {
  const ProactiveProposalCard({
    super.key,
    required this.proposal,
    required this.onLaunch,
    required this.onDismiss,
  });

  static ValueKey<String> cardKey(int id) => ValueKey('proactive-proposal-$id');
  static ValueKey<String> launchKey(int id) => ValueKey('proactive-launch-$id');
  static ValueKey<String> dismissKey(int id) => ValueKey('proactive-dismiss-$id');

  final ProactiveProposal proposal;
  final Future<void> Function() onLaunch;
  final VoidCallback onDismiss;

  @override
  State<ProactiveProposalCard> createState() => _ProactiveProposalCardState();
}

class _ProactiveProposalCardState extends State<ProactiveProposalCard> {
  bool _hovered = false;
  bool _launching = false;

  Future<void> _handleLaunch() async {
    if (_launching) return;
    setState(() => _launching = true);
    try {
      await widget.onLaunch();
    } finally {
      if (mounted) setState(() => _launching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.proposal;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final hasProject = p.project.isNotEmpty;
    final projectLabel = hasProject ? p.project : l.proactiveCardGenericProject;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF141019),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: kAccent.withValues(alpha: _hovered ? 0.5 : 0.26),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  hasProject ? Icons.folder_outlined : Icons.tips_and_updates_outlined,
                  size: 13,
                  color: kAccent.withValues(alpha: 0.9),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    projectLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.labelSmall?.copyWith(
                      color: kAccent.withValues(alpha: 0.92),
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                ExcludeFocus(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _LaunchChip(
                        key: ProactiveProposalCard.launchKey(p.id),
                        label: l.proactiveCardLaunch,
                        tooltip: l.proactiveCardLaunchTooltip,
                        launching: _launching,
                        onTap: _handleLaunch,
                      ),
                      const SizedBox(width: 4),
                      _DismissChip(
                        key: ProactiveProposalCard.dismissKey(p.id),
                        tooltip: l.proactiveCardDismissTooltip,
                        enabled: !_launching,
                        onTap: widget.onDismiss,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              p.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.labelLarge?.copyWith(
                color: Colors.white,
                fontSize: 13.5,
                height: 1.25,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              p.why,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: t.bodySmall?.copyWith(
                color: Colors.white70,
                fontSize: 11.5,
                height: 1.3,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LaunchChip extends StatefulWidget {
  const _LaunchChip({
    super.key,
    required this.label,
    required this.tooltip,
    required this.launching,
    required this.onTap,
  });

  final String label;
  final String tooltip;
  final bool launching;
  final VoidCallback onTap;

  @override
  State<_LaunchChip> createState() => _LaunchChipState();
}

class _LaunchChipState extends State<_LaunchChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: widget.tooltip,
        waitDuration: const Duration(milliseconds: 500),
        child: MouseRegion(
          cursor: widget.launching ? SystemMouseCursors.basic : SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.launching ? null : widget.onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 7),
              decoration: BoxDecoration(
                color: kAccent.withValues(alpha: _hovered ? 0.28 : 0.16),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: kAccent.withValues(alpha: _hovered ? 0.7 : 0.45),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.launching)
                    const SizedBox.square(
                      dimension: 11,
                      child: CircularProgressIndicator(strokeWidth: 1.6, color: Color(0xFFE7DAFF)),
                    )
                  else
                    const Icon(Icons.play_arrow_rounded, size: 14, color: Color(0xFFE7DAFF)),
                  const SizedBox(width: 2),
                  Text(
                    widget.label,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFE7DAFF),
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
}

class _DismissChip extends StatefulWidget {
  const _DismissChip({
    super.key,
    required this.tooltip,
    required this.enabled,
    required this.onTap,
  });

  final String tooltip;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_DismissChip> createState() => _DismissChipState();
}

class _DismissChipState extends State<_DismissChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: widget.tooltip,
        waitDuration: const Duration(milliseconds: 500),
        child: MouseRegion(
          cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.enabled ? widget.onTap : null,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: _hovered ? Colors.white12 : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Icon(
                Icons.close_rounded,
                size: 14,
                color: _hovered ? Colors.white : Colors.white54,
              ),
            ),
          ),
        ),
      );
}
