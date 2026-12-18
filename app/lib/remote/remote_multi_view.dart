import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../app/main_view.dart';
import '../app/proactive_proposals_panel.dart';
import '../app/pin_pad.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../usage/usage.dart';
import '../usage/usage_rings.dart';
import 'phone_hosts.dart';
import 'protocol.dart';
import 'remote_assistant.dart';
import 'remote_projects.dart';
import 'remote_settings.dart';

/// Pairs a persisted host configuration with its live [RemoteAssistant] connection.
class RemoteHostSession {
  RemoteHostSession({required this.config, required this.assistant});

  PhoneHostConfig config;
  final RemoteAssistant assistant;
}

/// Multi-Minerva screen on the phone when 2 or more computers are configured.
///
/// Shows every Minerva's interactive orb simultaneously in a clean split screen (2-up stack/side,
/// 2×2 grid for 3–4, scrollable 2-column grid for 5+), with clear per-orb mic/speaking state,
/// individual mute & solo controls, per-host Projects & Settings, unified scrollable Limits page, and automatic
/// full-screen display focus (with a one-tap return to the multi-orb grid) whenever a Minerva
/// shows a view (`show`/`html`/`graph`/`form`/`video`).
class RemoteMultiView extends StatelessWidget {
  const RemoteMultiView({
    super.key,
    required this.sessions,
    required this.focusedDisplayHostId,
    required this.onFocusDisplay,
    required this.onOpenHosts,
    required this.onSoloMic,
    this.primaryHostListenable,
    this.onSetPrimary,
  });

  static const backToOrbsKey = ValueKey('multi-back-to-orbs');
  static const limitsButtonKey = ValueKey('multi-limits-button');
  static const hostsButtonKey = ValueKey('multi-hosts-button');

  static ValueKey<String> tileKey(String id) => ValueKey('multi-tile-$id');
  static ValueKey<String> orbKey(String id) => ValueKey('multi-orb-$id');
  static ValueKey<String> statusKey(String id) => ValueKey('multi-status-$id');
  static ValueKey<String> micButtonKey(String id) => ValueKey('multi-mic-$id');
  static ValueKey<String> soloButtonKey(String id) => ValueKey('multi-solo-$id');
  static ValueKey<String> openViewKey(String id) => ValueKey('multi-open-view-$id');
  static ValueKey<String> hostProjectsButtonKey(String id) => ValueKey('multi-projects-$id');

  final List<RemoteHostSession> sessions;
  final String? focusedDisplayHostId;
  final ValueChanged<String?> onFocusDisplay;
  final VoidCallback onOpenHosts;
  final ValueChanged<String> onSoloMic;
  final Listenable? primaryHostListenable;
  final Future<void> Function(String id)? onSetPrimary;

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[
      for (final s in sessions) ...[s.assistant, s.assistant.display, s.assistant.projects, s.assistant.usage],
    ];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => LayoutBuilder(
        builder: (context, box) {
          // Each host gets the full display viewport (minus the top focus banner and bottom status bar).
          final displaySize = Size(box.maxWidth, math.max(0, box.maxHeight - 96));
          for (final s in sessions) {
            s.assistant.setDisplaySize(displaySize);
          }

          final focused = focusedDisplayHostId == null
              ? null
              : sessions.where((s) => s.config.id == focusedDisplayHostId && !s.assistant.display.isEmpty).firstOrNull;
          if (focused != null) {
            return _FocusedHostDisplay(
              session: focused,
              sessions: sessions,
              onBackToOrbs: () => onFocusDisplay(null),
              onSwitchDisplay: onFocusDisplay,
              onOpenHosts: onOpenHosts,
              primaryHostListenable: primaryHostListenable,
              onSetPrimary: onSetPrimary,
            );
          }

          final unmutedReadyCount = sessions.where((s) => s.assistant.ready && !s.assistant.micMuted && !s.assistant.muted).length;

          return Column(
            children: [
              Expanded(
                child: _SplitOrbGrid(
                  sessions: sessions,
                  unmutedReadyCount: unmutedReadyCount,
                  onFocusDisplay: onFocusDisplay,
                  onSoloMic: onSoloMic,
                  primaryHostListenable: primaryHostListenable,
                  onSetPrimary: onSetPrimary,
                ),
              ),
              _MultiBottomBar(
                sessions: sessions,
                onOpenHosts: onOpenHosts,
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SplitOrbGrid extends StatelessWidget {
  const _SplitOrbGrid({
    required this.sessions,
    required this.unmutedReadyCount,
    required this.onFocusDisplay,
    required this.onSoloMic,
    this.primaryHostListenable,
    this.onSetPrimary,
  });

  final List<RemoteHostSession> sessions;
  final int unmutedReadyCount;
  final ValueChanged<String?> onFocusDisplay;
  final ValueChanged<String> onSoloMic;
  final Listenable? primaryHostListenable;
  final Future<void> Function(String id)? onSetPrimary;

  Widget _tile(RemoteHostSession s, {required bool compact}) => _HostOrbTile(
        key: RemoteMultiView.tileKey(s.config.id),
        session: s,
        sessions: sessions,
        compact: compact,
        isSoloActive: s.assistant.ready && !s.assistant.micMuted && !s.assistant.muted && unmutedReadyCount == 1,
        onOpenView: () => onFocusDisplay(s.config.id),
        onSoloMic: () => onSoloMic(s.config.id),
        primaryHostListenable: primaryHostListenable,
        onSetPrimary: onSetPrimary,
      );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final landscape = box.maxWidth > box.maxHeight;
          const hDiv = Divider(height: 1, thickness: 1, color: Colors.white12);
          const vDiv = VerticalDivider(width: 1, thickness: 1, color: Colors.white12);

          if (sessions.length == 2) {
            if (landscape) {
              return Row(
                children: [
                  Expanded(child: _tile(sessions[0], compact: false)),
                  vDiv,
                  Expanded(child: _tile(sessions[1], compact: false)),
                ],
              );
            }
            return Column(
              children: [
                Expanded(child: _tile(sessions[0], compact: false)),
                hDiv,
                Expanded(child: _tile(sessions[1], compact: false)),
              ],
            );
          }

          if (sessions.length == 3) {
            return Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Expanded(child: _tile(sessions[0], compact: true)),
                      vDiv,
                      Expanded(child: _tile(sessions[1], compact: true)),
                    ],
                  ),
                ),
                hDiv,
                Expanded(child: _tile(sessions[2], compact: false)),
              ],
            );
          }

          if (sessions.length == 4) {
            return Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Expanded(child: _tile(sessions[0], compact: true)),
                      vDiv,
                      Expanded(child: _tile(sessions[1], compact: true)),
                    ],
                  ),
                ),
                hDiv,
                Expanded(
                  child: Row(
                    children: [
                      Expanded(child: _tile(sessions[2], compact: true)),
                      vDiv,
                      Expanded(child: _tile(sessions[3], compact: true)),
                    ],
                  ),
                ),
              ],
            );
          }

          // 5 or more Minervas: scrollable 2-column grid with hairline dividers.
          return ColoredBox(
            color: Colors.white12,
            child: GridView.builder(
              itemCount: sessions.length,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                childAspectRatio: 0.85,
                mainAxisSpacing: 1,
                crossAxisSpacing: 1,
              ),
              itemBuilder: (context, i) => _tile(sessions[i], compact: true),
            ),
          );
        },
      );
}

class _HostOrbTile extends StatelessWidget {
  const _HostOrbTile({
    super.key,
    required this.session,
    required this.sessions,
    required this.compact,
    required this.isSoloActive,
    required this.onOpenView,
    required this.onSoloMic,
    this.primaryHostListenable,
    this.onSetPrimary,
  });

  final RemoteHostSession session;
  final List<RemoteHostSession> sessions;
  final bool compact;
  final bool isSoloActive;
  final VoidCallback onOpenView;
  final VoidCallback onSoloMic;
  final Listenable? primaryHostListenable;
  final Future<void> Function(String id)? onSetPrimary;

  @override
  Widget build(BuildContext context) {
    final a = session.assistant;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final running = a.projects.known ? a.projects.runningCount : a.backgroundJobs;
    final showConfirmOwner = a.ready && a.foreignVoice && !a.muted && a.pinPrompt == null;
    final showCancelListening = a.ready && !a.muted && a.pinPrompt == null && (a.foreignVoice || a.canCancelListening);

    return Container(
      decoration: BoxDecoration(
        color: Colors.black,
        border: a.isSpeaking ? Border.all(color: kAccent.withValues(alpha: 0.75), width: 1.5) : null,
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Interactive presence orb in the center of the tile.
          Padding(
            padding: EdgeInsets.only(top: compact ? 36 : 40, bottom: compact ? 20 : 28),
            child: LayoutBuilder(
              builder: (context, box) {
                final orbSize = 0.6 * math.min(box.maxWidth, box.maxHeight);
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    Opacity(
                      opacity: a.ready ? 1.0 : 0.45,
                      child: PresenceView(signal: a.presence, background: Colors.black),
                    ),
                    Center(
                      child: SizedBox.square(
                        dimension: math.max(56, orbSize),
                        child: ClipOval(
                          child: GestureDetector(
                            key: RemoteMultiView.orbKey(session.config.id),
                            behavior: HitTestBehavior.opaque,
                            onTap: a.ready ? a.toggleMicMute : null,
                            onLongPress: a.ready ? onSoloMic : null,
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),

          // Top header bar: connection dot, name, status pill, and compact per-host controls.
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 4, 2),
              child: Row(
                children: [
                  _ConnectionDot(ready: a.ready, hasError: a.error != null),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      session.config.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: (compact ? t.labelMedium : t.labelLarge)?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      flex: 0,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 140),
                        child: _HostStatusPill(
                          key: RemoteMultiView.statusKey(session.config.id),
                          assistant: a,
                          onTapMute: a.ready ? a.toggleMicMute : null,
                        ),
                      ),
                    ),
                  ],
                  IconButton(
                    key: RemoteMultiView.micButtonKey(session.config.id),
                    tooltip: a.micMuted ? l.micOffTap : l.micOff,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                    iconSize: 18,
                    icon: Icon(
                      a.micMuted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
                      color: !a.ready
                          ? Colors.white24
                          : a.micMuted
                              ? kPresenceMicMutedNote
                              : (a.wakeActive ? const Color(0xFF7DD3FC) : paceGreen),
                    ),
                    onPressed: a.ready ? a.toggleMicMute : null,
                  ),
                  IconButton(
                    key: RemoteMultiView.soloButtonKey(session.config.id),
                    tooltip: l.remoteMultiSoloMic,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                    iconSize: 17,
                    icon: Icon(
                      Icons.hearing_outlined,
                      color: !a.ready
                          ? Colors.white24
                          : isSoloActive
                              ? kAccent
                              : Colors.white38,
                    ),
                    onPressed: a.ready ? onSoloMic : null,
                  ),
                  IconButton(
                    tooltip: l.settings,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                    iconSize: 17,
                    icon: const Icon(Icons.tune, color: Colors.white54),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => RemoteSettingsPage(
                          assistant: a,
                          title: session.config.name,
                          isPrimaryHost: onSetPrimary == null
                              ? null
                              : () => PhoneHostStore.primaryHostId([for (final s in sessions) s.config]) == session.config.id,
                          primaryHostListenable: primaryHostListenable,
                          onSetPrimary: onSetPrimary == null ? null : () => onSetPrimary!(session.config.id),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Bottom strip inside tile: status pill (compact), offline note, confirm owner, view chip, workers badge.
          Positioned(
            left: 8,
            right: 8,
            bottom: 6,
            child: Row(
              children: [
                if (compact)
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _HostStatusPill(
                        key: RemoteMultiView.statusKey(session.config.id),
                        assistant: a,
                        onTapMute: a.ready ? a.toggleMicMute : null,
                      ),
                    ),
                  )
                else if (!a.ready && a.linkNote.isNotEmpty)
                  Expanded(
                    child: Text(
                      a.linkNote,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.bodySmall?.copyWith(color: kAccent, fontStyle: FontStyle.italic, fontSize: 11),
                    ),
                  )
                else if (a.error != null)
                  Expanded(
                    child: Text(
                      a.error!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.bodySmall?.copyWith(color: Colors.redAccent, fontSize: 11),
                    ),
                  )
                else
                  const Spacer(),
                if (showConfirmOwner)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InkWell(
                      onTap: a.confirmOwner,
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1A2540),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0xFF5690FF).withValues(alpha: 0.6)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.fingerprint, size: 14, color: Color(0xFF93C5FD)),
                            if (!compact) ...[
                              const SizedBox(width: 4),
                              Text(l.confirmOwnerButton,
                                  style: t.labelSmall?.copyWith(color: const Color(0xFFDBEAFE), fontSize: 11)),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                if (showCancelListening)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Tooltip(
                      message: l.cancelListeningTooltip,
                      child: InkWell(
                        onTap: a.cancelListening,
                        borderRadius: BorderRadius.circular(14),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFF331117),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: const Color(0xFFFF4D5A).withValues(alpha: 0.75)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.close_rounded, size: 14, color: Color(0xFFFF8A93)),
                              if (!compact) ...[
                                const SizedBox(width: 4),
                                Text(l.cancel,
                                    style: t.labelSmall?.copyWith(color: const Color(0xFFFFC2C7), fontSize: 11)),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                if (!a.display.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InkWell(
                      key: RemoteMultiView.openViewKey(session.config.id),
                      onTap: onOpenView,
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: kAccent.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: kAccent.withValues(alpha: 0.6)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.open_in_full, size: 12, color: Colors.white),
                            const SizedBox(width: 4),
                            Text(l.remoteMultiShowView,
                                style: t.labelSmall?.copyWith(color: Colors.white, fontSize: 11)),
                          ],
                        ),
                      ),
                    ),
                  ),
                IconButton(
                  key: RemoteMultiView.hostProjectsButtonKey(session.config.id),
                  tooltip: l.projectsPage,
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                  iconSize: 18,
                  icon: Badge(
                    isLabelVisible: a.ready && running > 0,
                    backgroundColor: kPresenceWorkerAccent,
                    textColor: Colors.black,
                    label: Text('$running'),
                    child: Icon(
                      Icons.folder_outlined,
                      color: a.ready && running > 0 ? kPresenceWorkerAccent : Colors.white54,
                    ),
                  ),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => RemoteProjectsPage(assistant: a, title: session.config.name),
                    ),
                  ),
                ),
              ],
            ),
          ),

          // PIN prompt scoped to this Minerva if its host asks to confirm the owner.
          if (a.pinPrompt case final prompt?)
            ColoredBox(
              color: const Color(0xCC000000),
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: PinPad(
                    prompt: prompt,
                    onSubmit: a.submitPin,
                    onCancel: a.cancelPin,
                    assistantName: session.config.name,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _HostStatusPill extends StatelessWidget {
  const _HostStatusPill({super.key, required this.assistant, this.onTapMute});

  final RemoteAssistant assistant;
  final VoidCallback? onTapMute;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final (String label, Color color, bool tappable) = switch (assistant) {
      final a when a.isSpeaking => (l.remoteMultiSpeaking, kAccent, false),
      final a when a.isQueuedToSpeak => (l.remoteMultiQueued, const Color(0xFF94A3B8), false),
      final a when !a.ready => (l.remoteHostsOffline, Colors.white38, false),
      final a when a.muted => (l.micMuted, Colors.redAccent, false),
      final a when a.micMuted => (l.micOff, kPresenceMicMutedNote, true),
      final a when a.wakeActive => (l.remoteMultiListening, const Color(0xFF7DD3FC), false),
      _ => (l.remoteMultiListening, paceGreen, false),
    };

    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color, fontSize: 10.5),
      ),
    );

    if (!tappable || onTapMute == null) return pill;
    return GestureDetector(onTap: onTapMute, child: pill);
  }
}

class _ConnectionDot extends StatelessWidget {
  const _ConnectionDot({required this.ready, this.hasError = false});

  final bool ready;
  final bool hasError;

  @override
  Widget build(BuildContext context) {
    final color = hasError ? Colors.redAccent : (ready ? paceGreen : kAccent);
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: ready ? [BoxShadow(color: color.withValues(alpha: 0.5), blurRadius: 5)] : null,
      ),
    );
  }
}

class _MultiBottomBar extends StatelessWidget {
  const _MultiBottomBar({
    required this.sessions,
    required this.onOpenHosts,
  });

  final List<RemoteHostSession> sessions;
  final VoidCallback onOpenHosts;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Container(
      height: StatusBar.height,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: const BoxDecoration(
        color: Colors.black,
        border: Border(top: BorderSide(color: Colors.white12)),
      ),
      child: Row(
        children: [
          Flexible(
            child: TextButton.icon(
              key: RemoteMultiView.limitsButtonKey,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 40),
              ),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => RemoteMultiUsagePage(sessions: sessions)),
              ),
              icon: const Icon(Icons.donut_large, size: 18, color: Colors.white70),
              label: Text(
                l.remoteMultiLimits,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ),
          ),
          const Spacer(),
          IconButton(
            key: RemoteMultiView.hostsButtonKey,
            tooltip: l.remoteHostsTitle,
            onPressed: onOpenHosts,
            icon: Badge(
              backgroundColor: Colors.white24,
              textColor: Colors.white,
              label: Text('${sessions.length}'),
              child: const Icon(Icons.devices, color: Colors.white70),
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-screen display view for one Minerva in multi-host mode, with a top banner clearly naming
/// which Minerva owns the view and a one-tap button back to the multi-orb grid.
class _FocusedHostDisplay extends StatelessWidget {
  const _FocusedHostDisplay({
    required this.session,
    required this.sessions,
    required this.onBackToOrbs,
    required this.onSwitchDisplay,
    required this.onOpenHosts,
    this.primaryHostListenable,
    this.onSetPrimary,
  });

  final RemoteHostSession session;
  final List<RemoteHostSession> sessions;
  final VoidCallback onBackToOrbs;
  final ValueChanged<String?> onSwitchDisplay;
  final VoidCallback onOpenHosts;
  final Listenable? primaryHostListenable;
  final Future<void> Function(String id)? onSetPrimary;

  @override
  Widget build(BuildContext context) {
    final a = session.assistant;
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final otherWithView = sessions.where((s) => s.config.id != session.config.id && !s.assistant.display.isEmpty).toList();
    final running = a.projects.known ? a.projects.runningCount : a.backgroundJobs;

    return Column(
      children: [
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: const BoxDecoration(
            color: Colors.black,
            border: Border(bottom: BorderSide(color: Colors.white12)),
          ),
          child: Row(
            children: [
              TextButton.icon(
                key: RemoteMultiView.backToOrbsKey,
                onPressed: onBackToOrbs,
                icon: const Icon(Icons.grid_view_rounded, size: 17, color: kAccent),
                label: Text(l.remoteMultiAllOrbs, style: const TextStyle(color: kAccent, fontSize: 13)),
              ),
              const SizedBox(width: 4),
              _ConnectionDot(ready: a.ready, hasError: a.error != null),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  session.config.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.labelLarge?.copyWith(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
              if (a.isSpeaking)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: _HostStatusPill(assistant: a),
                ),
              for (final other in otherWithView.take(2))
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: ActionChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(other.config.name, style: const TextStyle(fontSize: 11)),
                    onPressed: () => onSwitchDisplay(other.config.id),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: MainView(
            assistant: a,
            compactOrb: 96,
            orbTap: a.ready,
            background: Colors.black,
            leading: a.ready
                ? Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: UsageRings(monitor: a.usage, dialSize: 34),
                  )
                : null,
            actions: [
              if (a.ready) ProactiveTriggerButton(assistant: a),
              IconButton(
                tooltip: l.projectsPage,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 38, height: 38),
                style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                icon: Badge(
                  isLabelVisible: a.ready && running > 0,
                  backgroundColor: kPresenceWorkerAccent,
                  textColor: Colors.black,
                  label: Text('$running'),
                  child: Icon(Icons.folder_outlined, color: running > 0 && a.ready ? kPresenceWorkerAccent : Colors.white54),
                ),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => RemoteProjectsPage(assistant: a, title: session.config.name)),
                ),
              ),
              IconButton(
                tooltip: l.settings,
                icon: const Icon(Icons.tune, color: Colors.white54),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => RemoteSettingsPage(
                      assistant: a,
                      title: session.config.name,
                      isPrimaryHost: onSetPrimary == null
                          ? null
                          : () => PhoneHostStore.primaryHostId([for (final s in sessions) s.config]) == session.config.id,
                      primaryHostListenable: primaryHostListenable,
                      onSetPrimary: onSetPrimary == null ? null : () => onSetPrimary!(session.config.id),
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: l.remoteHostsTitle,
                icon: const Icon(Icons.devices, color: Colors.white54),
                onPressed: onOpenHosts,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Scrollable usage limits page showing one section per configured Minerva.
class RemoteMultiUsagePage extends StatelessWidget {
  const RemoteMultiUsagePage({super.key, required this.sessions});

  final List<RemoteHostSession> sessions;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final listenables = <Listenable>[for (final s in sessions) ...[s.assistant, s.assistant.usage]];
    return Scaffold(
      appBar: AppBar(title: Text(l.remoteMultiLimits), backgroundColor: Theme.of(context).scaffoldBackgroundColor),
      body: ListenableBuilder(
        listenable: Listenable.merge(listenables),
        builder: (context, _) {
          final now = DateTime.now();
          final t = Theme.of(context).textTheme;
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            itemCount: sessions.length,
            separatorBuilder: (_, _) => const Divider(height: 28, color: Colors.white12),
            itemBuilder: (context, i) {
              final s = sessions[i];
              final a = s.assistant;
              final providers = a.usage.shown;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _ConnectionDot(ready: a.ready, hasError: a.error != null),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.config.name,
                          style: t.titleMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (providers.isNotEmpty) UsageRings(monitor: a.usage, dialSize: 28),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (providers.isEmpty)
                    Text(
                      !a.ready ? a.linkNote : l.remoteMultiLimitsNone,
                      style: t.bodySmall?.copyWith(color: !a.ready ? kAccent : Colors.white54),
                    )
                  else
                    for (final u in providers) _ProviderUsageSection(usage: u, now: now),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _ProviderUsageSection extends StatelessWidget {
  const _ProviderUsageSection({required this.usage, required this.now});

  final ProviderUsage usage;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final limits = ringOrder(usage.windows);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: const Color(0xFF141019),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox.square(dimension: 16, child: ProviderLogo(usage.provider)),
              const SizedBox(width: 8),
              Text(usage.provider.label, style: t.labelLarge?.copyWith(color: Colors.white)),
            ],
          ),
          const SizedBox(height: 6),
          for (final w in limits) _limitRow(context, l, t, w),
        ],
      ),
    );
  }

  Widget _limitRow(BuildContext context, AppLocalizations l, TextTheme t, UsageWindow w) {
    final left = w.leftAt(now);
    final p = w.projectAt(now);
    final color = paceColor(p.percent);
    final limit = switch (w.kind) {
      UsageKind.session => l.usageSessionLimit,
      UsageKind.week => l.usageWeekLimit,
      UsageKind.other => l.usageOtherLimit(((w.minutes ?? 0) / 60).round()),
    };
    final resets = w.resetsAt;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(w.scope == null ? limit : '${w.scope} · $limit',
                    style: t.bodySmall?.copyWith(color: Colors.white70)),
                if (resets != null && resets.isAfter(now))
                  Text(l.usageResets(_when(context, resets)),
                      style: t.bodySmall?.copyWith(color: Colors.white38, fontSize: 11)),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Text(
            l.usageLeft(left.round()),
            style: t.bodySmall?.copyWith(color: color, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  String _when(BuildContext context, DateTime t) {
    final tag = Localizations.localeOf(context).toLanguageTag();
    final locale = DateFormat.localeExists(tag) ? tag : 'en';
    final local = t.toLocal();
    final days = DateTime.utc(local.year, local.month, local.day)
        .difference(DateTime.utc(now.year, now.month, now.day))
        .inDays;
    if (days == 0) return DateFormat.Hm(locale).format(local);
    if (days < 7) return DateFormat('E HH:mm', locale).format(local);
    return DateFormat.MMMd(locale).format(local);
  }
}


/// Manages paired Minerva computers on the phone: select primary for Android assist, add (QR or link),
/// rename, open settings, or remove.
class RemoteHostsPage extends StatelessWidget {
  const RemoteHostsPage({
    super.key,
    required this.sessionsListenable,
    required this.getSessions,
    required this.onAddByQr,
    required this.onAddByLink,
    required this.onRename,
    required this.onRemove,
    this.onSetPrimary,
  });

  static const addQrKey = ValueKey('hosts-add-qr');
  static const addLinkKey = ValueKey('hosts-add-link');

  static ValueKey<String> primaryButtonKey(String id) => ValueKey('host-primary-$id');
  static ValueKey<String> primaryBadgeKey(String id) => ValueKey('host-primary-badge-$id');

  final Listenable sessionsListenable;
  final List<RemoteHostSession> Function() getSessions;
  final VoidCallback onAddByQr;
  final Future<bool> Function(String link, {String? name}) onAddByLink;
  final Future<void> Function(String id, String name) onRename;
  final Future<void> Function(String id) onRemove;
  final Future<void> Function(String id)? onSetPrimary;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(l.remoteHostsTitle), backgroundColor: Theme.of(context).scaffoldBackgroundColor),
      body: ListenableBuilder(
        listenable: sessionsListenable,
        builder: (context, _) {
          final sessions = getSessions();
          final primaryId = PhoneHostStore.primaryHostId([for (final s in sessions) s.config]);
          final listenables = <Listenable>[for (final s in sessions) s.assistant];
          return ListenableBuilder(
            listenable: Listenable.merge(listenables),
            builder: (context, _) => ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                if (sessions.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Text(
                      l.remoteHostsPrimaryHelp,
                      style: t.bodySmall?.copyWith(color: Colors.white54),
                    ),
                  ),
                for (final s in sessions)
                  Builder(builder: (context) {
                    final isPrimary = s.config.id == primaryId;
                    return ListTile(
                      contentPadding: const EdgeInsets.only(left: 16, right: 8),
                      minLeadingWidth: 12,
                      horizontalTitleGap: 10,
                      leading: Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: _ConnectionDot(ready: s.assistant.ready, hasError: s.assistant.error != null),
                      ),
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(
                              s.config.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (isPrimary) ...[
                            const SizedBox(width: 6),
                            Container(
                              key: primaryBadgeKey(s.config.id),
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                              decoration: BoxDecoration(
                                color: kAccent.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: kAccent.withValues(alpha: 0.5)),
                              ),
                              child: Text(
                                l.remoteHostsPrimaryBadge,
                                maxLines: 1,
                                style: t.labelSmall?.copyWith(color: kAccent, fontSize: 10.5),
                              ),
                            ),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        '${s.assistant.ready ? l.remoteHostsConnected : l.remoteHostsOffline} · ${RemoteProtocol.relayHost(s.config.relay)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white54),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            key: primaryButtonKey(s.config.id),
                            tooltip: isPrimary ? l.remoteHostsPrimaryTooltip : l.remoteHostsSetPrimaryTooltip,
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                            icon: Icon(
                              isPrimary ? Icons.star_rounded : Icons.star_outline_rounded,
                              size: 20,
                              color: isPrimary ? kAccent : Colors.white38,
                            ),
                            onPressed: onSetPrimary == null
                                ? null
                                : () {
                                    if (!isPrimary) onSetPrimary!(s.config.id);
                                  },
                          ),
                          IconButton(
                            key: ValueKey('host-edit-${s.config.id}'),
                            tooltip: l.remoteHostsEditTitle,
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                            icon: const Icon(Icons.edit_outlined, size: 20, color: Colors.white70),
                            onPressed: () => _editName(context, s.config),
                          ),
                          IconButton(
                            tooltip: l.settings,
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                            icon: const Icon(Icons.tune, size: 20, color: Colors.white70),
                            onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => RemoteSettingsPage(
                                  assistant: s.assistant,
                                  title: s.config.name,
                                  isPrimaryHost: onSetPrimary == null
                                      ? null
                                      : () => PhoneHostStore.primaryHostId([for (final e in getSessions()) e.config]) ==
                                          s.config.id,
                                  primaryHostListenable: sessionsListenable,
                                  onSetPrimary: onSetPrimary == null ? null : () => onSetPrimary!(s.config.id),
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            key: ValueKey('host-remove-${s.config.id}'),
                            tooltip: l.remoteRemove,
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                            icon: const Icon(Icons.delete_outline, size: 20, color: Colors.redAccent),
                            onPressed: () => _confirmRemove(context, s.config),
                          ),
                        ],
                      ),
                    );
                  }),
                const Divider(height: 24, color: Colors.white12),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: FilledButton.icon(
                    key: addQrKey,
                    onPressed: () {
                      Navigator.of(context).pop();
                      onAddByQr();
                    },
                    icon: const Icon(Icons.qr_code_scanner),
                    label: Text(l.remoteHostsAddQr),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: OutlinedButton.icon(
                    key: addLinkKey,
                    onPressed: () => _addLinkDialog(context),
                    icon: const Icon(Icons.link),
                    label: Text(l.remoteHostsAddLink),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _editName(BuildContext context, PhoneHostConfig config) async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _RenameHostDialog(initialName: config.name),
    );
    if (result != null && result.trim().isNotEmpty) await onRename(config.id, result.trim());
  }

  Future<void> _confirmRemove(BuildContext context, PhoneHostConfig config) async {
    final l = AppLocalizations.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.remoteHostsRemoveTitle(config.name)),
        content: Text(l.remoteHostsRemoveBody(config.name)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.remoteRemove),
          ),
        ],
      ),
    );
    if (ok == true) await onRemove(config.id);
  }

  Future<void> _addLinkDialog(BuildContext context) async {
    final l = AppLocalizations.of(context);
    final defaultName = PhoneHostStore.defaultNameFor([for (final s in getSessions()) s.config]);
    final res = await showDialog<({String name, String link})>(
      context: context,
      builder: (_) => _AddLinkDialog(initialName: defaultName),
    );
    if (res == null || res.link.trim().isEmpty) return;
    if (!context.mounted) return;
    Navigator.of(context).pop();
    final ok = await onAddByLink(res.link.trim(), name: res.name.trim());
    if (!ok && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(l.notMinervaCode)));
    }
  }
}

class _RenameHostDialog extends StatefulWidget {
  const _RenameHostDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameHostDialog> createState() => _RenameHostDialogState();
}

class _RenameHostDialogState extends State<_RenameHostDialog> {
  late final _controller = TextEditingController(text: widget.initialName);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l.remoteHostsEditTitle),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(labelText: l.remoteHostsNameLabel, hintText: l.remoteHostsNameHint),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, _controller.text), child: Text(l.save)),
      ],
    );
  }
}

class _AddLinkDialog extends StatefulWidget {
  const _AddLinkDialog({required this.initialName});

  final String initialName;

  @override
  State<_AddLinkDialog> createState() => _AddLinkDialogState();
}

class _AddLinkDialogState extends State<_AddLinkDialog> {
  late final _nameCtrl = TextEditingController(text: widget.initialName);
  final _linkCtrl = TextEditingController();

  @override
  void dispose() {
    _nameCtrl.dispose();
    _linkCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l.remoteHostsAdd),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _nameCtrl,
            decoration: InputDecoration(labelText: l.remoteHostsNameLabel, hintText: l.remoteHostsNameHint),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _linkCtrl,
            autofocus: true,
            decoration: InputDecoration(
              labelText: l.remoteHostsLinkLabel,
              hintText: 'minerva://pair?r=...&k=...',
            ),
            onSubmitted: (_) => Navigator.pop(context, (name: _nameCtrl.text, link: _linkCtrl.text)),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(
          onPressed: () => Navigator.pop(context, (name: _nameCtrl.text, link: _linkCtrl.text)),
          child: Text(l.pairConfirmAction),
        ),
      ],
    );
  }
}
