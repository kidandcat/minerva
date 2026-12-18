import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../display/display.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import 'assistant_ui.dart';
import 'pin_pad.dart';
import 'proactive_proposals_panel.dart';

const kBackground = Color(0xFF07050A);
const kAccent = Color(0xFFA87CFF);

/// The app's theme. The phone passes true black as [background], so an OLED screen switches
/// those pixels off.
ThemeData minervaTheme({Color background = kBackground}) => ThemeData(
      brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(seedColor: kAccent, brightness: Brightness.dark),
      scaffoldBackgroundColor: background,
    );

/// Free space left around the idle orb in a viewport of [size].
class OrbLayout {
  const OrbLayout({
    required this.orbSize,
    required this.sideRoom,
    required this.topRoom,
    required this.showSides,
    required this.columnWidth,
    required this.showTop,
  });

  /// Minimum width at each side of the orb for a side column of project cards.
  static const minSide = 200.0;

  /// Minimum viewport width for side columns.
  static const minWide = 600.0;

  /// Minimum room above the orb for the temporary ad-hoc workers strip.
  static const minTop = 48.0;

  /// Computes where side columns and the top ad-hoc strip fit around the orb in [size].
  factory OrbLayout.of(Size size) {
    final orb = 0.6 * size.shortestSide;
    final sideRoom = (size.width - orb) / 2 - 8;
    final topRoom = (size.height - orb) / 2;
    final showSides = size.width >= minWide && sideRoom >= minSide;
    final preferred = (size.width * 0.3).clamp(220.0, 340.0).toDouble();
    final columnWidth = showSides ? math.min(sideRoom, preferred) : 0.0;
    final showTop = topRoom >= minTop && size.width >= 320;
    return OrbLayout(
      orbSize: orb,
      sideRoom: sideRoom,
      topRoom: topRoom,
      showSides: showSides,
      columnWidth: columnWidth,
      showTop: showTop,
    );
  }

  final double orbSize;
  final double sideRoom;
  final double topRoom;
  final bool showSides;
  final double columnWidth;
  final bool showTop;
}

/// The main screen, the same on the desktop and on the phone: the presence orb, always in the
/// middle, the display on top of it (a view takes the whole screen), the projects/workers board
/// floating around the orb while nothing is shown, and a slim bar of status notes and actions
/// (activity status is silent so only the orb shows thinking/speaking; the orb turns red while Minerva is
/// muted, i.e. nobody can hear the Mac).
class MainView extends StatelessWidget {
  const MainView({
    super.key,
    required this.assistant,
    this.actions = const [],
    this.leading,
    this.board,
    this.reserveTopForWorkers = false,
    this.compactOrb = 180,
    this.showDisplay = true,
    this.micKeys = false,
    this.orbTap = false,
    this.background,
  });

  final AssistantUi assistant;

  /// Extra buttons at the end of the status bar.
  final List<Widget> actions;

  /// What the status bar shows at its start (the providers' usage).
  final Widget? leading;

  /// What floats around the orb while nothing is shown on the display (projects in up to two
  /// side columns, plus temporary ad-hoc workers at the top).
  final Widget? board;

  /// True while [board] occupies the top band above the orb (temporary ad-hoc workers strip),
  /// so proactive proposal cards stay below the orb without overlapping it.
  final bool reserveTopForWorkers;

  /// Size of the corner orb while something is on screen.
  final double compactOrb;

  /// Draws the display (false while the full view has become the orb).
  final bool showDisplay;

  /// While this view has the keyboard, the space bar (unless the user is typing in a field),
  /// ⌘⇧M and a click on the orb (the one in the middle, or the corner one under a view) mute or
  /// unmute only the microphone; Minerva keeps speaking. The status bar then says how to unmute.
  /// There is no mute button.
  final bool micKeys;

  /// A tap on the orb (or on the mic-muted note) mutes or unmutes the microphone without the
  /// keys: the phone's, which mutes or unmutes the desktop's (the mute is one for both).
  final bool orbTap;

  /// The orb's click area: the middle orb's while nothing is shown, the corner orb's under a view.
  static const orbTapKey = ValueKey('orb-tap');

  /// Fingerprint button shown only in automatic wake-word blue mode (`foreignVoice`).
  static const confirmOwnerKey = ValueKey('confirm-owner-button');

  /// Red cancel button shown in blue mode or during active/pending capture to exit blue mode and discard speech.
  static const cancelListeningKey = ValueKey('cancel-listening-button');

  /// Behind the orb and behind a view on the display (null: their own near-black ones). The phone
  /// uses true black, for OLED screens.
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final a = assistant;
    if (a.error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(AppLocalizations.of(context).startFailed('${a.error}'),
              style: const TextStyle(color: Colors.white70)),
        ),
      );
    }
    final showing = showDisplay && !a.display.isEmpty;
    final showConfirmOwner = a.ready && a.foreignVoice && !a.muted && a.pinPrompt == null;
    final showCancelListening = a.ready && !a.muted && a.pinPrompt == null && (a.foreignVoice || a.canCancelListening);
    final tapMutes = micKeys || orbTap;
    return _MicMuteKeys(
      enabled: micKeys,
      onToggle: a.toggleMicMute,
      child: LayoutBuilder(builder: (context, box) {
      final screen = Size(box.maxWidth, box.maxHeight - StatusBar.height);
      final layout = OrbLayout.of(screen);
      final showBoard = !showing && board != null;
      return Column(
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                // The display is transparent while empty, so the presence animation shows through.
                RepaintBoundary(
                  key: showDisplay ? a.screenKey : null,
                  child: ColoredBox(
                    color: background ?? Theme.of(context).scaffoldBackgroundColor,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        AnimatedOpacity(
                          opacity: showing ? 0 : 1,
                          duration: const Duration(milliseconds: 350),
                          child: showing
                              ? const SizedBox.expand()
                              : PresenceView(signal: a.presence, background: background ?? kPresenceBackground),
                        ),
                        // The header of each view leaves room for the corner orb.
                        // Saved project views scroll vertically; live conversation views stay fixed.
                        if (showDisplay)
                          DisplayView(
                            controller: a.display,
                            cornerReserve: Size.square(12 + compactOrb),
                            background: background,
                            scrollable: a.activeProjectViewId != null,
                          ),
                        // While something is on screen the presence shrinks to a large orb in the corner.
                        if (showing)
                          Positioned(
                            top: 12,
                            right: 12,
                            child: Stack(
                              children: [
                                PresenceView(signal: a.presence, compact: true, compactSize: compactOrb),
                                if (tapMutes)
                                  Positioned.fill(child: _OrbTap(key: MainView.orbTapKey, onTap: a.toggleMicMute)),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                // A click on the orb mutes or unmutes the mic, as the space bar does: only on the
                // visible orb (OrbLayout.orbSize, see PresenceView.fullExtent), not around it.
                if (tapMutes && !showing)
                  Center(
                    child: SizedBox.square(
                      dimension: layout.orbSize,
                      child: _OrbTap(key: MainView.orbTapKey, onTap: a.toggleMicMute),
                    ),
                  ),
                // Floating around the orb, over the presence, which stays in the middle.
                if (showBoard) Positioned.fill(child: board!),
                // Pending proactive suggestion cards centered around/below the idle orb.
                if (!showing && a.ready)
                  Positioned.fill(
                    child: ProactiveProposalsOverlay(
                      proposals: a.pendingProposals,
                      screen: screen,
                      orbLayout: layout,
                      sideInset: showBoard && layout.showSides ? layout.columnWidth : 0,
                      topOccupied: showBoard && reserveTopForWorkers,
                      onLaunch: a.launchProactiveProposal,
                      onDismiss: a.dismissProactiveProposal,
                    ),
                  ),
                // Blue-mode fingerprint & red cancel buttons under the orb.
                if ((showConfirmOwner || showCancelListening) && !showing)
                  Positioned(
                    top: math.min((screen.height + layout.orbSize) / 2 + 8, screen.height - 44),
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (showConfirmOwner)
                            _ConfirmOwnerButton(
                              key: MainView.confirmOwnerKey,
                              compact: false,
                              onTap: a.confirmOwner,
                            ),
                          if (showConfirmOwner && showCancelListening) const SizedBox(width: 8),
                          if (showCancelListening)
                            _CancelListeningButton(
                              key: MainView.cancelListeningKey,
                              compact: false,
                              onTap: a.cancelListening,
                            ),
                        ],
                      ),
                    ),
                  ),
                if ((showConfirmOwner || showCancelListening) && showing)
                  Positioned(
                    top: 12 + compactOrb - 32,
                    right: 12 + (compactOrb - (showConfirmOwner && showCancelListening ? 70 : 32)) / 2,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (showConfirmOwner)
                          _ConfirmOwnerButton(
                            key: MainView.confirmOwnerKey,
                            compact: true,
                            onTap: a.confirmOwner,
                          ),
                        if (showConfirmOwner && showCancelListening) const SizedBox(width: 6),
                        if (showCancelListening)
                          _CancelListeningButton(
                            key: MainView.cancelListeningKey,
                            compact: true,
                            onTap: a.cancelListening,
                          ),
                      ],
                    ),
                  ),
                // The PIN that confirms an order is the owner's, over everything.
                if (a.pinPrompt case final prompt?)
                  ColoredBox(
                    color: const Color(0xA6000000),
                    child: Center(
                      child: PinPad(
                        prompt: prompt,
                        onSubmit: a.submitPin,
                        onCancel: a.cancelPin,
                        assistantName: a.assistantName,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          // The workers' count only when side columns aren't shown (a view is shown, or the
          // window is narrow). Under a view, a home button clears it.
          StatusBar(
            assistant: a,
            actions: actions,
            leading: leading,
            jobs: board == null || !showBoard || !layout.showSides,
            onHome: showing ? a.goHome : null,
            micKeys: micKeys,
            onMicTap: orbTap ? a.toggleMicMute : null,
          ),
        ],
      );
    }),
    );
  }
}

class StatusBar extends StatelessWidget {
  const StatusBar({
    super.key,
    required this.assistant,
    this.actions = const [],
    this.leading,
    this.jobs = true,
    this.onHome,
    this.micKeys = false,
    this.onMicTap,
  });

  static const height = 52.0;

  static const homeKey = ValueKey('home-button');
  static const dismissProjectViewKey = ValueKey('dismiss-project-view-button');
  static const micMutedKey = ValueKey('mic-muted-note');

  final AssistantUi assistant;
  final List<Widget> actions;
  final Widget? leading;

  /// Shows how many background jobs run.
  final bool jobs;

  /// Back to the idle screen: a small home button after [leading] (null: no button, nothing is
  /// on screen). It lives in the bar, under the view, so it never covers the view nor changes
  /// its size.
  final VoidCallback? onHome;

  /// The space bar unmutes the microphone ([MainView.micKeys]): said in the mic-muted note.
  final bool micKeys;

  /// A tap on the mic-muted note unmutes the microphone (the phone's [MainView.orbTap]).
  final VoidCallback? onMicTap;

  @override
  Widget build(BuildContext context) {
    final a = assistant;
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    final narrow = MediaQuery.sizeOf(context).width < 600;
    // Status bar controls stay mouse-only: never retain keyboard focus or highlight on Space.
    return ExcludeFocus(
      child: Container(
        height: height,
        padding: EdgeInsets.symmetric(horizontal: narrow ? 4 : 16),
        child: Row(
          children: [
            if (leading != null && !(narrow && onHome != null)) leading!,
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 250),
              child: onHome == null
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: EdgeInsets.only(left: leading == null || narrow ? 0 : 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            key: StatusBar.homeKey,
                            tooltip: l.goHome,
                            onPressed: onHome,
                            iconSize: 20,
                            padding: narrow ? EdgeInsets.zero : null,
                            constraints: narrow ? const BoxConstraints.tightFor(width: 36, height: 36) : null,
                            style: narrow
                                ? const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap)
                                : null,
                            color: Colors.white38,
                            hoverColor: const Color(0x1FFFFFFF),
                            icon: const Icon(Icons.home_outlined),
                          ),
                          if (a.activeProjectViewId != null)
                            IconButton(
                              key: StatusBar.dismissProjectViewKey,
                              tooltip: l.projectViewDismissAndCloseTooltip,
                              onPressed: a.dismissActiveProjectView,
                              iconSize: 19,
                              padding: narrow ? EdgeInsets.zero : null,
                              constraints: narrow ? const BoxConstraints.tightFor(width: 36, height: 36) : null,
                              style: narrow
                                  ? const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap)
                                  : null,
                              color: kAccent,
                              hoverColor: const Color(0x1FFFFFFF),
                              icon: const Icon(Icons.delete_outline_rounded),
                            ),
                        ],
                      ),
                    ),
            ),
            const Spacer(),
            if (!a.ready) ...[
              Text(a.linkNote.isNotEmpty ? a.linkNote : l.loadingVoice,
                  style: t.bodySmall?.copyWith(color: kAccent, fontStyle: FontStyle.italic)),
              const SizedBox(width: 16),
            ],
            if (jobs && a.ready && a.backgroundJobs > 0) ...[
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2, color: kAccent),
              ),
              const SizedBox(width: 8),
              Text(
                narrow ? '${a.backgroundJobs}' : l.backgroundJobs(a.backgroundJobs),
                style: t.bodySmall?.copyWith(color: kAccent),
              ),
              const SizedBox(width: 16),
            ],
            if (a.muted && !narrow) ...[
              Text(l.micMuted,
                  style: t.bodySmall?.copyWith(color: Colors.redAccent.withValues(alpha: 0.8))),
              const SizedBox(width: 8),
            ],
            if (a.ready && a.linkNote.isNotEmpty && !narrow) ...[
              const SizedBox(width: 16),
              Text(a.linkNote, style: t.bodySmall?.copyWith(color: kAccent)),
              const SizedBox(width: 8),
            ],
            // Only the mic is muted (Minerva still speaks); output muted says more and wins.
            if (a.micMuted && !a.muted) ...[
              _MicMutedNote(narrow: narrow, space: micKeys, onTap: onMicTap),
              const SizedBox(width: 8),
            ],
            ...actions,
          ],
      ),
      ),
    );
  }
}

/// Says that only the microphone is muted, and how to unmute it. Not a button on the Mac: the
/// space bar or ⌘⇧M toggle it; on the phone a tap on it (or on the orb) unmutes.
class _MicMutedNote extends StatelessWidget {
  const _MicMutedNote({required this.narrow, required this.space, this.onTap});

  final bool narrow;

  /// The space bar works here, so the note says so.
  final bool space;

  /// A tap unmutes (null: the note is not a button).
  final VoidCallback? onTap;

  static const _fg = kPresenceMicMutedNote;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final text = space ? l.micOffSpace : (onTap != null ? l.micOffTap : l.micOff);
    const icon = Icon(Icons.mic_off_rounded, size: 16, color: _fg);
    final Widget note = narrow
        ? Tooltip(message: text, child: onTap == null ? icon : const Padding(padding: EdgeInsets.all(8), child: icon))
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon,
              const SizedBox(width: 6),
              Text(text, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: _fg)),
            ],
          );
    if (onTap == null) return KeyedSubtree(key: StatusBar.micMutedKey, child: note);
    return GestureDetector(
      key: StatusBar.micMutedKey,
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: note,
    );
  }
}

/// A round click area over the orb (the circle that fills its box; its corners let clicks
/// through), with the click cursor.
class _OrbTap extends StatelessWidget {
  const _OrbTap({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ClipOval(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: const SizedBox.expand(),
          ),
        ),
      );
}

/// The space bar and ⌘⇧M mute or unmute the microphone, intercepted before the focus tree so
/// Space never activates a focused button (consuming the event with [KeyEventResult.handled])
/// while still leaving Space alone whenever an [EditableText] has focus (a form's field, PIN,
/// settings dialog). A web page in a view gets its keys natively, so they never reach here.
/// ⌘⇧M works also while typing.
class _MicMuteKeys extends StatefulWidget {
  const _MicMuteKeys({required this.enabled, required this.onToggle, required this.child});

  final bool enabled;
  final VoidCallback onToggle;
  final Widget child;

  @override
  State<_MicMuteKeys> createState() => _MicMuteKeysState();
}

class _MicMuteKeysState extends State<_MicMuteKeys> {
  bool _consumedSpace = false;
  bool _consumedCombo = false;
  KeyEvent? _lastHandled;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_onFocusKey);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
  }

  @override
  void didUpdateWidget(_MicMuteKeys oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) {
      _consumedSpace = false;
      _consumedCombo = false;
      _lastHandled = null;
    }
  }

  KeyEventResult _onFocusKey(KeyEvent e) {
    if (identical(e, _lastHandled)) return KeyEventResult.handled;
    return _handleKey(e) ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  bool _onHardwareKey(KeyEvent e) {
    // FocusManager invokes [_onFocusKey] ahead of every focused widget whenever a primaryFocus
    // exists; fall back here only when no focus node is active (FocusManager skips early
    // handlers when primaryFocus is null).
    if (FocusManager.instance.primaryFocus != null) return false;
    return _handleKey(e);
  }

  bool _handleKey(KeyEvent e) {
    if (!widget.enabled) return false;
    if (e is KeyUpEvent) {
      if (e.logicalKey == LogicalKeyboardKey.space && _consumedSpace) {
        _consumedSpace = false;
        _lastHandled = e;
        return true;
      }
      if (e.logicalKey == LogicalKeyboardKey.keyM && _consumedCombo) {
        _consumedCombo = false;
        _lastHandled = e;
        return true;
      }
      return false;
    }
    if (e is KeyRepeatEvent) {
      if ((e.logicalKey == LogicalKeyboardKey.space && _consumedSpace) ||
          (e.logicalKey == LogicalKeyboardKey.keyM && _consumedCombo)) {
        _lastHandled = e;
        return true;
      }
      return false;
    }
    if (e is! KeyDownEvent) return false;
    final kb = HardwareKeyboard.instance;
    final space = e.logicalKey == LogicalKeyboardKey.space &&
        !kb.isMetaPressed && !kb.isShiftPressed && !kb.isControlPressed && !kb.isAltPressed && !_typing();
    final combo = e.logicalKey == LogicalKeyboardKey.keyM &&
        kb.isMetaPressed && kb.isShiftPressed && !kb.isControlPressed && !kb.isAltPressed;
    if (!space && !combo) return false;
    if (space) _consumedSpace = true;
    if (combo) _consumedCombo = true;
    _lastHandled = e;
    widget.onToggle();
    return true;
  }

  static bool _typing() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onFocusKey);
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Small button visible only in automatic wake-word blue mode (`foreignVoice`): asks for the
/// owner's fingerprint/biometric (or PIN) to leave blue mode and restore level 3.
class _ConfirmOwnerButton extends StatelessWidget {
  const _ConfirmOwnerButton({super.key, required this.compact, required this.onTap});

  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Tooltip(
      message: l.confirmOwnerTooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: compact
              ? Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xD90A1426),
                    border: Border.all(color: kPresenceWakeAccent, width: 1.2),
                  ),
                  child: const Icon(Icons.fingerprint, size: 18, color: kPresenceWakeAccent2),
                )
              : Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xD90A1426),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: kPresenceWakeAccent, width: 1.2),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.fingerprint, size: 16, color: kPresenceWakeAccent2),
                      const SizedBox(width: 6),
                      Text(
                        l.confirmOwnerButton,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: kPresenceWakeAccent2,
                        ),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}

/// Red cancel button shown in automatic blue mode or during active/pending speech: exits blue mode
/// and immediately discards whatever was just heard without dispatching or executing it.
class _CancelListeningButton extends StatelessWidget {
  const _CancelListeningButton({super.key, required this.compact, required this.onTap});

  final bool compact;
  final VoidCallback onTap;

  static const _bg = Color(0xD9260A10);
  static const _border = Color(0xFFFF4D5A);
  static const _fg = Color(0xFFFF8A93);

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Tooltip(
      message: l.cancelListeningTooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: compact
              ? Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _bg,
                    border: Border.all(color: _border, width: 1.2),
                  ),
                  child: const Icon(Icons.close_rounded, size: 18, color: _fg),
                )
              : Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: _bg,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: _border, width: 1.2),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.close_rounded, size: 16, color: _fg),
                      const SizedBox(width: 6),
                      Text(
                        l.cancel,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: _fg,
                        ),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}
