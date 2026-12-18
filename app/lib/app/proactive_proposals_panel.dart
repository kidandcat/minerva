import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../store/store.dart';
import 'assistant_ui.dart';
import 'main_view.dart';
import 'workers_panel.dart';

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
          final narrow = MediaQuery.sizeOf(context).width < 600;
          return ExcludeFocus(
            child: IconButton(
              key: buttonKey,
              tooltip: generating ? l.proactiveTriggerGenerating : l.proactiveTriggerTooltip,
              padding: narrow ? EdgeInsets.zero : null,
              constraints: narrow ? const BoxConstraints.tightFor(width: 38, height: 38) : null,
              style: narrow ? const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap) : null,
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
///
/// Shares a single [ProjectCardExpansion] accordion across its cards so hovering (macOS) or
/// tapping (mobile) expands one proposal card smoothly to show its full title, reason, and task
/// detail while collapsing any other expanded proposal card.
class ProactiveProposalsOverlay extends StatefulWidget {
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

  @override
  State<ProactiveProposalsOverlay> createState() => _ProactiveProposalsOverlayState();
}

class _ProactiveProposalsOverlayState extends State<ProactiveProposalsOverlay> {
  static const _topBandKey = ValueKey('proactive-top-band');
  static const _bottomBandKey = ValueKey('proactive-bottom-band');

  final _expansion = ProjectCardExpansion();

  @override
  void initState() {
    super.initState();
    _expansion.addListener(_onExpansionChanged);
  }

  @override
  void dispose() {
    _expansion.removeListener(_onExpansionChanged);
    _expansion.dispose();
    super.dispose();
  }

  void _onExpansionChanged() {
    if (mounted) setState(() {});
  }

  Widget _buildCard(ProactiveProposal proposal, double width) => SizedBox(
        width: width,
        child: ProactiveProposalCard(
          key: ProactiveProposalCard.cardKey(proposal.id),
          proposal: proposal,
          expansion: _expansion,
          onLaunch: () => widget.onLaunch(proposal.id),
          onDismiss: () => widget.onDismiss(proposal.id),
        ),
      );

  Widget _buildRow(
    List<ProactiveProposal> items,
    double cardWidth, {
    required CrossAxisAlignment crossAxisAlignment,
  }) =>
      Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: crossAxisAlignment,
        children: [
          for (final (i, p) in items.indexed) ...[
            if (i > 0) const SizedBox(width: ProactiveTrayPlan.gap),
            _buildCard(p, cardWidth),
          ],
        ],
      );

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<ProactiveProposal>>(
        valueListenable: widget.proposals,
        builder: (context, raw, _) {
          final items = raw.where((p) => p.isPending).take(ProactiveProposalsOverlay.maxVisible).toList(growable: false);
          if (items.isEmpty || widget.orbLayout.topRoom < 56) return const SizedBox.shrink();

          final plan = ProactiveTrayPlan.compute(
            count: items.length,
            screen: widget.screen,
            orb: widget.orbLayout,
            sideInset: widget.sideInset,
            topOccupied: widget.topOccupied,
          );
          final bandHeight = widget.orbLayout.topRoom;
          final maxBandInnerH = math.max(0.0, bandHeight - 18);
          final expandedBandMaxH = math.max(maxBandInnerH, math.max(0.0, widget.screen.height - 24));

          final topItems = items.take(plan.topCount).toList(growable: false);
          final bottomItems = items.skip(plan.topCount).toList(growable: false);

          final topExpanded = topItems.any((p) => _expansion.isExpanded(ProactiveProposalCard.expansionId(p.id)));
          final bottomExpanded = plan.mode != ProactiveTrayMode.bottomColumn &&
              bottomItems.any((p) => _expansion.isExpanded(ProactiveProposalCard.expansionId(p.id)));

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
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: _buildRow(
                        bottomItems,
                        plan.bottomCardWidth,
                        crossAxisAlignment: CrossAxisAlignment.end,
                      ),
                    ),
                  ),
                ProactiveTrayMode.bottomRow || ProactiveTrayMode.splitTopBottom => SingleChildScrollView(
                    child: _buildRow(
                      bottomItems,
                      plan.bottomCardWidth,
                      crossAxisAlignment: CrossAxisAlignment.end,
                    ),
                  ),
              };

          final topBand = topItems.isEmpty
              ? null
              : Positioned(
                  key: _topBandKey,
                  top: 0,
                  bottom: 0,
                  left: widget.sideInset,
                  right: widget.sideInset,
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
                        constraints: BoxConstraints(maxHeight: topExpanded ? expandedBandMaxH : maxBandInnerH),
                        child: SingleChildScrollView(
                          child: _buildRow(
                            topItems,
                            plan.topCardWidth,
                            crossAxisAlignment: CrossAxisAlignment.start,
                          ),
                        ),
                      ),
                    ),
                  ),
                );

          final bottomBand = bottomItems.isEmpty
              ? null
              : Positioned(
                  key: _bottomBandKey,
                  top: 0,
                  bottom: 0,
                  left: widget.sideInset,
                  right: widget.sideInset,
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
                        constraints: BoxConstraints(maxHeight: bottomExpanded ? expandedBandMaxH : maxBandInnerH),
                        child: bottomContent(),
                      ),
                    ),
                  ),
                );

          // Render the expanded band last so it always sits above the opposite band if a very
          // tall expanded card reaches across a short viewport.
          final bands = <Widget>[
            if (topExpanded) ...[?bottomBand, ?topBand] else ...[?topBand, ?bottomBand],
          ];

          return KeyedSubtree(
            key: ProactiveProposalsOverlay.trayKey,
            child: Stack(
              fit: StackFit.expand,
              children: bands,
            ),
          );
        },
      );
}

/// A single proactive suggestion card styled like [ProjectCard]: project label, concise title,
/// 1–2 line reason, and direct Launch + Dismiss (`×`) buttons.
///
/// Stays compact when collapsed (1-line title, up to 2-line reason). Hovering (macOS) or tapping
/// (mobile) smoothly expands the card following [ProjectCard]'s pattern — removing `maxLines` and
/// `overflow` to reveal the full title, full reason, and task detail ([ProactiveProposal.prompt]).
/// When [expansion] is shared across cards, expanding one automatically collapses any other.
class ProactiveProposalCard extends StatefulWidget {
  const ProactiveProposalCard({
    super.key,
    required this.proposal,
    required this.onLaunch,
    required this.onDismiss,
    this.expansion,
  });

  static ValueKey<String> cardKey(int id) => ValueKey('proactive-proposal-$id');
  static ValueKey<String> titleKey(int id) => ValueKey('proactive-proposal-title-$id');
  static ValueKey<String> whyKey(int id) => ValueKey('proactive-proposal-why-$id');
  static ValueKey<String> promptKey(int id) => ValueKey('proactive-proposal-prompt-$id');
  static ValueKey<String> launchKey(int id) => ValueKey('proactive-launch-$id');
  static ValueKey<String> dismissKey(int id) => ValueKey('proactive-dismiss-$id');

  static String expansionId(int id) => 'proposal:$id';

  final ProactiveProposal proposal;
  final Future<void> Function() onLaunch;
  final VoidCallback onDismiss;

  /// Optional shared accordion coordinator; when null, the card manages its own expansion state.
  final ProjectCardExpansion? expansion;

  @override
  State<ProactiveProposalCard> createState() => _ProactiveProposalCardState();
}

class _ProactiveProposalCardState extends State<ProactiveProposalCard> {
  static const _expandDuration = Duration(milliseconds: 180);
  static const _hPad = 12.0;

  ProjectCardExpansion? _localExpansion;
  bool _hovered = false;
  bool _hoverSuppressed = false;
  bool _wasExpanded = false;
  bool _launching = false;

  ProjectCardExpansion get _expansion => widget.expansion ?? (_localExpansion ??= ProjectCardExpansion());

  String get _cardId => ProactiveProposalCard.expansionId(widget.proposal.id);

  bool get _wantsExpanded => _expansion.isExpanded(_cardId);

  @override
  void initState() {
    super.initState();
    _expansion.addListener(_onExpansionChanged);
    _wasExpanded = _wantsExpanded;
  }

  @override
  void didUpdateWidget(ProactiveProposalCard old) {
    super.didUpdateWidget(old);
    if (old.expansion != widget.expansion) {
      final prev = old.expansion ?? _localExpansion;
      prev?.removeListener(_onExpansionChanged);
      if (widget.expansion != null) {
        _localExpansion?.dispose();
        _localExpansion = null;
      }
      _expansion.addListener(_onExpansionChanged);
    }
    if (old.proposal.id != widget.proposal.id) {
      _hoverSuppressed = false;
    }
    _wasExpanded = _wantsExpanded;
  }

  @override
  void dispose() {
    (widget.expansion ?? _localExpansion)?.removeListener(_onExpansionChanged);
    _localExpansion?.dispose();
    super.dispose();
  }

  void _onExpansionChanged() {
    final nowExpanded = _wantsExpanded;
    if (nowExpanded != _wasExpanded) {
      setState(() => _wasExpanded = nowExpanded);
    }
  }

  void _onEnter(PointerEvent _, {required bool canExpand}) {
    if (!_hovered) setState(() => _hovered = true);
    if (canExpand && !_hoverSuppressed) {
      _expansion.hoverEnter(_cardId);
    }
  }

  void _onExit(PointerEvent _) {
    if (_hovered) setState(() => _hovered = false);
    _hoverSuppressed = false;
    _expansion.hoverExit(_cardId);
  }

  void _onTap() {
    final collapsed = _expansion.toggleTap(_cardId);
    _hoverSuppressed = collapsed && _hovered;
  }

  void _ensureVisible() {
    if (!mounted) return;
    scrollCardIntoView(context);
  }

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
    final defaultText = DefaultTextStyle.of(context).style;
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final hasProject = p.project.isNotEmpty;
    final projectLabel = hasProject ? p.project : l.proactiveCardGenericProject;
    final title = p.title.trim();
    final why = p.why.trim();
    final prompt = p.prompt.trim();
    final hasDistinctPrompt = prompt.isNotEmpty && prompt != why;

    final titleStyle = t.labelLarge?.copyWith(
      color: Colors.white,
      fontSize: 13.5,
      height: 1.25,
    );
    final whyStyle = t.bodySmall?.copyWith(
      color: Colors.white70,
      fontSize: 11.5,
      height: 1.3,
    );
    final expandedWhyStyle = t.bodySmall?.copyWith(
      color: hasDistinctPrompt ? Colors.white70 : Colors.white.withValues(alpha: 0.85),
      fontSize: 11.5,
      height: 1.35,
    );
    final promptStyle = t.bodySmall?.copyWith(
      color: Colors.white.withValues(alpha: 0.85),
      fontSize: 11.5,
      height: 1.35,
    );
    final resolvedTitle = defaultText.merge(titleStyle);
    final resolvedWhy = defaultText.merge(whyStyle);

    return LayoutBuilder(
      builder: (context, box) {
        final contentWidth = math.max(0.0, box.maxWidth - 2 - 2 * _hPad);
        final titleOverflows = textExceedsMaxLines(
          title,
          style: resolvedTitle,
          maxLines: 1,
          maxWidth: contentWidth,
          textDirection: textDirection,
          textScaler: textScaler,
        );
        final whyOverflows = textExceedsMaxLines(
          why,
          style: resolvedWhy,
          maxLines: 2,
          maxWidth: contentWidth,
          textDirection: textDirection,
          textScaler: textScaler,
        );
        final canExpand = hasDistinctPrompt || titleOverflows || whyOverflows;
        final expanded = canExpand && _wantsExpanded;

        return MouseRegion(
          cursor: canExpand ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (e) => _onEnter(e, canExpand: canExpand),
          onExit: _onExit,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: canExpand ? _onTap : null,
            child: AnimatedContainer(
              duration: _expandDuration,
              curve: Curves.easeOutCubic,
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: _hPad, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF141019),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: kAccent.withValues(alpha: expanded ? 0.62 : (_hovered ? 0.5 : 0.26)),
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
                  AnimatedSize(
                    duration: _expandDuration,
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topLeft,
                    onEnd: () {
                      if (expanded) _ensureVisible();
                    },
                    child: SizedBox(
                      width: double.infinity,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(height: 4),
                          Text(
                            title,
                            key: ProactiveProposalCard.titleKey(p.id),
                            maxLines: expanded ? null : 1,
                            overflow: expanded ? null : TextOverflow.ellipsis,
                            style: titleStyle,
                          ),
                          if (why.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              why,
                              key: ProactiveProposalCard.whyKey(p.id),
                              maxLines: expanded ? null : 2,
                              overflow: expanded ? null : TextOverflow.ellipsis,
                              style: expanded ? expandedWhyStyle : whyStyle,
                            ),
                          ],
                          if (expanded && hasDistinctPrompt) ...[
                            if (why.isNotEmpty)
                              const Padding(
                                padding: EdgeInsets.symmetric(vertical: 5),
                                child: Divider(height: 1, thickness: 1, color: Colors.white12),
                              )
                            else
                              const SizedBox(height: 4),
                            Text(
                              prompt,
                              key: ProactiveProposalCard.promptKey(p.id),
                              style: promptStyle,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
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
            onTap: widget.launching ? () {} : widget.onTap,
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
            onTap: widget.enabled ? widget.onTap : () {},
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
