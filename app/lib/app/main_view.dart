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

/// The main screen, the same on the desktop and on the phone: the presence orb, always in the
/// middle, the display on top of it (a view takes the whole screen), columns of cards floating at
/// the orb's sides while nothing is shown, and a slim bar of status notes and actions (the transcript and the activity are spoken, not shown; the orb
/// turns red when the mic is muted).
class MainView extends StatelessWidget {
  const MainView({
    super.key,
    required this.assistant,
    this.actions = const [],
    this.leading,
    this.left,
    this.right,
    this.compactOrb = 180,
    this.showDisplay = true,
    this.muteKey,
    this.background,
  });

  final AssistantUi assistant;

  /// Extra buttons at the end of the status bar.
  final List<Widget> actions;

  /// What the status bar shows at its start (the providers' usage).
  final Widget? leading;

  /// What floats at the left of the orb (the projects on the desktop). Not in a narrow window,
  /// nor while the display shows something.
  final Widget? left;

  /// What floats at the right of the orb (the background workers on the desktop). Not in a narrow
  /// window, nor while the display shows something (the status bar counts them then).
  final Widget? right;

  /// How narrow the room at a side of the orb may be for a column of cards there.
  static const _minSide = 200.0;

  /// Size of the corner orb while something is on screen.
  final double compactOrb;

  /// Draws the display (false while it is shown elsewhere, as a widget over other apps).
  final bool showDisplay;

  /// The name of the key that unmutes the mic, for the status bar (null: the space bar's note).
  final String? muteKey;

  /// Behind the orb and behind a view on the display (null: their own near-black ones). The phone
  /// uses true black, for OLED screens.
  final Color? background;

  void _tapOrb() {
    if (!assistant.ready) return;
    HapticFeedback.selectionClick();
    assistant.toggleMute();
  }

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
    final wide = MediaQuery.sizeOf(context).width >= 600;
    return LayoutBuilder(builder: (context, box) {
      // The room the full orb (0.6 of the short side, see below) leaves at each side of it.
      final screen = Size(box.maxWidth, box.maxHeight - StatusBar.height);
      final room = (screen.width - 0.6 * screen.shortestSide) / 2 - 8;
      // A view on the display takes the whole screen: the cards at the sides go away meanwhile.
      final sides = wide && !showing && room >= _minSide;
      Widget aside(Widget panel) => ConstrainedBox(constraints: BoxConstraints(maxWidth: room), child: panel);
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
                          child: showing ? const SizedBox.expand() : PresenceView(signal: a.presence, background: background ?? kPresenceBackground),
                        ),
                        // The header of each view leaves room for the corner orb.
                        if (showDisplay)
                          DisplayView(
                              controller: a.display, cornerReserve: Size.square(12 + compactOrb), background: background),
                        // The full orb: the sphere and its inner rings, ~0.3 of the short side around the center.
                        // Tapping it (or the corner orb) mutes or unmutes the mic.
                        if (!showing)
                          LayoutBuilder(
                            builder: (context, box) => Center(
                              child: ClipOval(
                                child: _OrbTap(
                                  onTap: _tapOrb,
                                  child: SizedBox.square(dimension: 0.6 * box.biggest.shortestSide),
                                ),
                              ),
                            ),
                          ),
                        // While something is on screen the presence shrinks to a large orb in the corner.
                        if (showing)
                          Positioned(
                            top: 12,
                            right: 12,
                            child: _OrbTap(
                              onTap: _tapOrb,
                              child: PresenceView(signal: a.presence, compact: true, compactSize: compactOrb),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                // Floating at the orb's sides, over the presence, which stays in the middle.
                if (sides && left != null) Positioned(left: 0, top: 0, bottom: 0, child: aside(left!)),
                if (sides && right != null) Positioned(right: 0, top: 0, bottom: 0, child: aside(right!)),
                // The PIN that confirms an order is the owner's, over everything.
                if (a.pinPrompt case final prompt?)
                  ColoredBox(
                    color: const Color(0xA6000000),
                    child: Center(child: PinPad(prompt: prompt, onSubmit: a.submitPin, onCancel: a.cancelPin)),
                  ),
              ],
            ),
          ),
          // The workers' count only when their cards are not on screen (a view is shown, or the
          // window is narrow).
          StatusBar(
              assistant: a, actions: actions, leading: leading, jobs: right == null || !sides, muteKey: muteKey),
        ],
      );
    });
  }
}

class StatusBar extends StatelessWidget {
  const StatusBar(
      {super.key, required this.assistant, this.actions = const [], this.leading, this.jobs = true, this.muteKey});

  static const height = 52.0;

  final AssistantUi assistant;
  final List<Widget> actions;
  final Widget? leading;

  /// Shows how many background jobs run.
  final bool jobs;

  /// See [MainView.muteKey].
  final String? muteKey;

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
          if (a.muted && !narrow)
            Text(muteKey == null ? l.micMuted : l.micMutedKey(muteKey!),
                style: t.bodySmall?.copyWith(color: Colors.redAccent.withValues(alpha: 0.8))),
          if (a.ready && a.linkNote.isNotEmpty && !narrow) ...[
            const SizedBox(width: 16),
            Text(a.linkNote, style: t.bodySmall?.copyWith(color: kAccent)),
          ],
          ...actions,
        ],
      ),
    );
  }
}

/// Tap target over the orb, with a pointer cursor on desktop.
class _OrbTap extends StatelessWidget {
  const _OrbTap({required this.onTap, required this.child});

  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: child),
      );
}
