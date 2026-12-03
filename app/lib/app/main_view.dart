import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../display/display.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import 'assistant_ui.dart';
import 'pin_pad.dart';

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
/// (the transcript and the activity are spoken, not shown; the orb turns red while Minerva is
/// muted, i.e. nobody can hear the Mac).
class MainView extends StatelessWidget {
  const MainView({
    super.key,
    required this.assistant,
    this.actions = const [],
    this.leading,
    this.board,
    this.compactOrb = 180,
    this.showDisplay = true,
    this.showMicButton = false,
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

  /// Size of the corner orb while something is on screen.
  final double compactOrb;

  /// Draws the display (false while it is shown elsewhere, as a widget over other apps).
  final bool showDisplay;

  /// Shows the mic-only mute button in the status bar and enables the ⌘⇧M shortcut.
  final bool showMicButton;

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
    return _MicMuteShortcut(
      enabled: showMicButton,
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
                        if (showDisplay)
                          DisplayView(
                              controller: a.display, cornerReserve: Size.square(12 + compactOrb), background: background),
                        // While something is on screen the presence shrinks to a large orb in the corner.
                        if (showing)
                          Positioned(
                            top: 12,
                            right: 12,
                            child: PresenceView(signal: a.presence, compact: true, compactSize: compactOrb),
                          ),
                      ],
                    ),
                  ),
                ),
                // Floating around the orb, over the presence, which stays in the middle.
                if (showBoard) Positioned.fill(child: board!),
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
            onToggleMic: showMicButton ? a.toggleMicMute : null,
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
    this.onToggleMic,
  });

  static const height = 52.0;

  static const homeKey = ValueKey('home-button');
  static const micMuteKey = ValueKey('mic-mute-button');

  final AssistantUi assistant;
  final List<Widget> actions;
  final Widget? leading;

  /// Shows how many background jobs run.
  final bool jobs;

  /// Back to the idle screen: a small home button after [leading] (null: no button, nothing is
  /// on screen). It lives in the bar, under the view, so it never covers the view nor changes
  /// its size.
  final VoidCallback? onHome;

  /// Mutes or unmutes only the microphone without muting Minerva's voice (null: no mic button).
  final VoidCallback? onToggleMic;

  @override
  Widget build(BuildContext context) {
    final a = assistant;
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    final narrow = MediaQuery.sizeOf(context).width < 600;
    return Container(
      height: height,
      padding: EdgeInsets.symmetric(horizontal: narrow ? 4 : 16),
      child: Row(
        children: [
          ?leading,
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 250),
            child: onHome == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: EdgeInsets.only(left: leading == null ? 0 : 8),
                    child: IconButton(
                      key: StatusBar.homeKey,
                      tooltip: l.goHome,
                      onPressed: onHome,
                      iconSize: 20,
                      color: Colors.white38,
                      hoverColor: const Color(0x1FFFFFFF),
                      icon: const Icon(Icons.home_outlined),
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
          if (onToggleMic != null)
            _MicMuteButton(
              micMuted: a.micMuted,
              outputMuted: a.muted,
              narrow: narrow,
              onPressed: onToggleMic!,
            ),
          ...actions,
        ],
      ),
    );
  }
}

class _MicMuteButton extends StatelessWidget {
  const _MicMuteButton({
    required this.micMuted,
    required this.outputMuted,
    required this.narrow,
    required this.onPressed,
  });

  final bool micMuted;
  final bool outputMuted;
  final bool narrow;
  final VoidCallback onPressed;

  static const _activeFg = Color(0xFFFF8BA7);

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    if (!micMuted) {
      return IconButton(
        key: StatusBar.micMuteKey,
        tooltip: l.muteMicTooltip,
        onPressed: onPressed,
        icon: const Icon(Icons.mic_none_rounded, color: Colors.white54),
      );
    }
    if (!narrow && !outputMuted) {
      return Padding(
        padding: const EdgeInsets.only(right: 4),
        child: Tooltip(
          message: l.unmuteMicTooltip,
          child: TextButton.icon(
            key: StatusBar.micMuteKey,
            onPressed: onPressed,
            style: TextButton.styleFrom(
              foregroundColor: _activeFg,
              backgroundColor: kPresenceMicMutedAccent.withValues(alpha: 0.18),
              side: BorderSide(color: kPresenceMicMutedAccent.withValues(alpha: 0.55)),
              shape: const StadiumBorder(),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              visualDensity: VisualDensity.compact,
            ),
            icon: const Icon(Icons.mic_off_rounded, size: 18),
            label: Text(l.micOff),
          ),
        ),
      );
    }
    return IconButton(
      key: StatusBar.micMuteKey,
      tooltip: l.unmuteMicTooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        backgroundColor: kPresenceMicMutedAccent.withValues(alpha: 0.18),
        side: BorderSide(color: kPresenceMicMutedAccent.withValues(alpha: 0.55)),
      ),
      icon: const Icon(Icons.mic_off_rounded, color: _activeFg),
    );
  }
}

/// Listens to ⌘⇧M without claiming widget focus (so [PinPad] and text fields keep theirs).
class _MicMuteShortcut extends StatefulWidget {
  const _MicMuteShortcut({required this.enabled, required this.onToggle, required this.child});

  final bool enabled;
  final VoidCallback onToggle;
  final Widget child;

  @override
  State<_MicMuteShortcut> createState() => _MicMuteShortcutState();
}

class _MicMuteShortcutState extends State<_MicMuteShortcut> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  bool _onKey(KeyEvent e) {
    if (!widget.enabled || e is! KeyDownEvent) return false;
    if (e.logicalKey != LogicalKeyboardKey.keyM) return false;
    final kb = HardwareKeyboard.instance;
    if (!kb.isMetaPressed || !kb.isShiftPressed || kb.isControlPressed || kb.isAltPressed) return false;
    widget.onToggle();
    return true;
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
