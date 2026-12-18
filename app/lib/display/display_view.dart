/// The display widget: current view (a genui surface) with header and
/// transitions.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:genui/genui.dart';

import 'display_controller.dart';
import 'theme.dart';

/// Fills its parent with the current display view. Transparent while the
/// controller [DisplayController.isEmpty] (so an idle animation behind it
/// shows through).
class DisplayView extends StatelessWidget {
  const DisplayView({
    super.key,
    required this.controller,
    this.cornerReserve = Size.zero,
    this.scale,
    this.background,
    this.scrollable = false,
  });

  /// Scroll view wrapping the body when [scrollable] is true (opened saved `project_view`s).
  static const scrollViewKey = ValueKey('display-scrollable-body');

  /// Subtle desktop scrollbar wrapping [scrollViewKey] when [scrollable] is true.
  static const scrollbarKey = ValueKey('display-scrollbar');

  /// Pinned header region when [scrollable] is true so title/subtitle stay visible while scrolling.
  static const pinnedHeaderKey = ValueKey('display-pinned-header');

  final DisplayController controller;

  /// Area in the top-right corner, from the edges, covered by something on top of the
  /// display (the orb). The view's header leaves it free.
  final Size cornerReserve;

  /// The display's scale ([DisplayScale]); null: from the width.
  final double? scale;

  /// Behind a view, flat (null: the themed near-black with a faint glow from
  /// the top left). The phone uses true black, for OLED screens.
  final Color? background;

  /// Enables vertical scrolling for the view body with a pinned header (used only for
  /// opened saved `project_view`s). Live conversation `show` views stay non-scrollable.
  final bool scrollable;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final double width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final double s = scale ?? DisplayScale.forWidth(width);
        return Theme(
          data: displayThemeData().copyWith(platform: Theme.of(context).platform),
          child: DisplayScale(
            s: s,
            child: DisplayScope(
              runtime: controller,
              child: Material(
                type: MaterialType.transparency,
                child: DefaultTextStyle(
                  style: DisplayText(s).body,
                  child: ListenableBuilder(
                    listenable: controller,
                    builder: (context, _) => _build(context, s),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _build(BuildContext context, double s) {
    final DisplayViewEntry? entry = controller.current;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      decoration: entry == null
          ? const BoxDecoration()
          : background != null
          ? BoxDecoration(color: background)
          : const BoxDecoration(
              color: DisplayColors.background,
              gradient: RadialGradient(
                center: Alignment(-0.85, -1.0),
                radius: 1.6,
                colors: [Color(0xFF150F1F), DisplayColors.background],
              ),
            ),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 320),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.025),
              end: Offset.zero,
            ).animate(animation),
            child: child,
          ),
        ),
        child: entry == null
            ? const SizedBox.expand(key: ValueKey('display-empty'))
            : _ViewPage(
                key: ValueKey('view-${entry.seq}'),
                entry: entry,
                controller: controller,
                cornerReserve: cornerReserve,
                scrollable: scrollable,
              ),
      ),
    );
  }
}

/// Routes A2UI user actions to the controller.
class _ActionDelegate implements ActionDelegate {
  const _ActionDelegate(this.controller);

  final DisplayController controller;

  @override
  bool handleEvent(
    BuildContext context,
    UiEvent event,
    SurfaceContext genUiContext,
    Widget Function(SurfaceDefinition, Catalog, String, DataContext)
    buildWidget,
  ) {
    if (event is! UserActionEvent) return false;
    controller.handleAction(
      genUiContext.surfaceId,
      event.sourceComponentId,
      event.name,
      event.context,
    );
    return true;
  }
}

/// One view. Live views never scroll: content that does not fit is cut (with a fade at the bottom),
/// and the overflow is reported to the controller so the model learns to show less. Saved
/// `project_view`s pass [scrollable] = true so long reports scroll cleanly below a pinned header.
class _ViewPage extends StatefulWidget {
  const _ViewPage({
    super.key,
    required this.entry,
    required this.controller,
    required this.cornerReserve,
    required this.scrollable,
  });

  final DisplayViewEntry entry;
  final DisplayController controller;
  final Size cornerReserve;
  final bool scrollable;

  @override
  State<_ViewPage> createState() => _ViewPageState();
}

class _ViewPageState extends State<_ViewPage> {
  final ScrollController _clip = ScrollController();
  final GlobalKey _content = GlobalKey();
  bool _overflowing = false;

  /// The page is drawn at this fraction of the display's scale, so that it fits: a live display
  /// never scrolls, so a view a bit too tall shrinks (text, gaps, images, all alike) down to
  /// [_minFit] before anything is cut. It grows back when the content gets shorter.
  double _fit = 1;
  static const double _minFit = 0.62;

  /// Adjustments of [_fit] since the content or the width last changed (capped, so it settles),
  /// and the largest scale seen to fit (0: none yet) and the smallest seen to overflow (2:
  /// none yet), between which it bisects.
  int _fits = 0;
  double _fitOk = 0;
  double _fitBad = 2;
  double _width = 0;

  void _refit() {
    _fits = 0;
    _fitOk = 0;
    _fitBad = 2;
  }

  DisplayViewEntry get entry => widget.entry;
  DisplayController get controller => widget.controller;

  static bool _isDesktop(BuildContext context) => switch (Theme.of(context).platform) {
    TargetPlatform.macOS || TargetPlatform.windows || TargetPlatform.linux => true,
    _ => false,
  };

  @override
  void didUpdateWidget(_ViewPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scrollable) {
      _fit = 1;
      _overflowing = false;
    }
    // The controller changed something: the content may have, so fit it again.
    _refit();
  }

  void _measure() {
    if (!mounted) return;
    final bool current = controller.current?.seq == entry.seq;
    // A scrollable project view or a page of the screen's height (a form, a custom page,
    // a graph) never overflows or shrinks to fit.
    if (widget.scrollable || !_clip.hasClients) {
      if (current) controller.reportOverflow(0);
      if (_overflowing || (widget.scrollable && _fit != 1)) {
        setState(() {
          _overflowing = false;
          if (widget.scrollable) _fit = 1;
        });
      }
      return;
    }
    final ScrollPosition pos = _clip.position;
    if (!pos.hasContentDimensions) return;
    final double view = pos.viewportDimension;
    final double px = pos.maxScrollExtent;
    final RenderObject? box = _content.currentContext?.findRenderObject();
    final double content = px > 0
        ? view + px
        : box is RenderBox && box.hasSize
        ? box.size.height
        : view;
    // Smaller text wraps less (and grids take more columns), so the height does not follow
    // the scale: step a bit short of the ratio, then bisect between what fits and what not.
    final bool over = px > 0.5;
    if (over) {
      _fitBad = math.min(_fitBad, _fit);
    } else {
      _fitOk = math.max(_fitOk, _fit);
    }
    double next = _fit;
    if (over && _fit > _minFit) {
      next = _fitOk > 0
          ? (_fitOk + _fit) / 2
          : _fit * math.pow(view / content, 0.85) * 0.98;
    } else if (!over && _fit < 1 && content < view * 0.97) {
      next = _fitBad <= 1
          ? (_fit + _fitBad) / 2
          : _fit * math.pow(view * 0.97 / content, 0.85);
    }
    if (_fitOk > 0 && _fitBad - _fitOk < 0.015) next = _fitOk;
    next = next.clamp(_minFit, 1.0);
    if ((next - _fit).abs() > 0.004 && _fits < 12) {
      _fits++;
      setState(() => _fit = next);
      return;
    }
    // Out of steps while cut: settle on the largest scale that fitted.
    if (over && _fitOk > 0 && _fitOk < _fit) {
      setState(() => _fit = _fitOk);
      return;
    }
    // The outgoing page of a transition is still laid out; only the current one reports.
    if (current) controller.reportOverflow(px, fit: _fit);
    if ((px > 0) != _overflowing) setState(() => _overflowing = px > 0);
  }

  @override
  void dispose() {
    _clip.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    final Widget surface = Surface(
      key: ValueKey('surface-${entry.surfaceId}'),
      surfaceContext: controller.surfaceContext(entry.surfaceId),
      actionDelegate: _ActionDelegate(controller),
    );
    if (entry.kind == 'video' || entry.edgeToEdge) return surface;

    final double base = DisplayScale.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth != _width) {
          _width = constraints.maxWidth;
          _refit();
          WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
        }
        final bool fills =
            entry.kind == 'form' || entry.kind == 'html' || entry.fills;
        final double s = (fills || widget.scrollable) ? base : base * _fit;
        return DisplayScale(
          s: s,
          child: DefaultTextStyle(
            style: DisplayText(s).body,
            child: _page(context, constraints, s, base, fills, surface),
          ),
        );
      },
    );
  }

  /// The page at scale [s]; [base] is the display's scale before fitting (the width the
  /// content may take does not shrink with it, so a shrunk view uses the screen's width).
  Widget _page(
    BuildContext context,
    BoxConstraints constraints,
    double s,
    double base,
    bool fills,
    Widget surface,
  ) {
    final double hPad = (constraints.maxWidth * 0.045).clamp(28 * s, 120 * s);
    final bool narrow = constraints.maxWidth < 600;
    final double headerTopPad = widget.scrollable && narrow ? 28 * s : 44 * s;
    final double headerGap = widget.scrollable ? (narrow ? 16 * s : 20 * s) : 34 * s;
    // Keep the header clear of whatever sits in the top-right corner (the orb): the title
    // wraps before it, and the body starts below it.
    final double rightGap =
        hPad + math.max(0, (constraints.maxWidth - 2 * hPad - 1560 * base) / 2);
    final Size reserve = widget.cornerReserve;
    final Widget header = Padding(
      padding: EdgeInsets.only(right: math.max(0, reserve.width - rightGap)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: math.max(0, reserve.height - headerTopPad - headerGap),
        ),
        child: _Header(entry: entry),
      ),
    );
    // A form gets the page's height and scrolls its own fields, so its submit button is
    // always visible; nothing is cut. A custom page fills it too, and so does a graph.
    if (fills) {
      return Padding(
        padding: EdgeInsets.fromLTRB(hPad, headerTopPad, hPad, 32 * s),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 1560 * base),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                SizedBox(height: headerGap),
                Expanded(child: surface),
              ],
            ),
          ),
        ),
      );
    }
    // Saved project views scroll vertically under a pinned header (which also keeps
    // scrolled content strictly below the top-right corner orb).
    if (widget.scrollable) {
      final Widget body = ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: SingleChildScrollView(
          key: DisplayView.scrollViewKey,
          controller: _clip,
          padding: EdgeInsets.fromLTRB(hPad, 16 * s, hPad, 72 * s),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 1560 * base),
              child: KeyedSubtree(key: _content, child: surface),
            ),
          ),
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            key: DisplayView.pinnedHeaderKey,
            padding: EdgeInsets.fromLTRB(hPad, headerTopPad, hPad, headerGap),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 1560 * base),
                child: header,
              ),
            ),
          ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 1560 * base),
                child: Divider(
                  height: 1,
                  thickness: 1,
                  color: DisplayColors.border.withValues(alpha: 0.55),
                ),
              ),
            ),
          ),
          Expanded(
            child: _isDesktop(context)
                ? RawScrollbar(
                    key: DisplayView.scrollbarKey,
                    controller: _clip,
                    thumbVisibility: true,
                    interactive: true,
                    thickness: 5,
                    radius: const Radius.circular(4),
                    thumbColor: DisplayColors.borderStrong.withValues(alpha: 0.42),
                    padding: const EdgeInsets.only(right: 4, top: 6, bottom: 10),
                    child: body,
                  )
                : body,
          ),
        ],
      );
    }
    final Widget page = SingleChildScrollView(
      controller: _clip,
      physics: const NeverScrollableScrollPhysics(),
      child: Padding(
        key: _content,
        padding: EdgeInsets.fromLTRB(hPad, 44 * s, hPad, 48 * s),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 1560 * base),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                SizedBox(height: 34 * s),
                surface,
              ],
            ),
          ),
        ),
      ),
    );
    if (!_overflowing) return page;
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (rect) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Colors.white, Colors.white, Colors.transparent],
        stops: [0, 0.9, 1],
      ).createShader(rect),
      child: page,
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.entry});

  final DisplayViewEntry entry;

  @override
  Widget build(BuildContext context) {
    final t = DisplayText.of(context);
    final double s = t.s;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 72 * s,
          height: 3 * s,
          child: entry.partial
              ? LinearProgressIndicator(
                  minHeight: 3 * s,
                  color: DisplayColors.accent,
                  backgroundColor: DisplayColors.border,
                )
              : const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        DisplayColors.accent,
                        DisplayColors.accentSecondary,
                      ],
                    ),
                  ),
                ),
        ),
        SizedBox(height: 18 * s),
        if (entry.title.isNotEmpty)
          Text(entry.title, style: t.title)
        else
          SizedBox(height: t.title.fontSize! * 1.15),
        if (entry.subtitle != null) ...[
          SizedBox(height: 10 * s),
          RichDisplayText(entry.subtitle!, style: t.subtitle),
        ],
      ],
    );
  }
}
