import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../app/settings.dart';
import '../l10n/l10n.dart';
import '../presence/presence.dart';
import 'assist_overlay_bridge.dart';
import 'remote_multi_view.dart';

/// Frameless, cardless transparent Android digital assistant overlay.
///
/// Floats directly over the live underlying app or lock screen inside [AssistActivity] with:
/// - **Minerva's real holographic shader** ([PresenceView] running `shaders/presence.frag` with a
///   transparent backdrop, full 3D dot shell, plasma, FFT spectrum bars, radar sweep and worker rings).
/// - **Full-screen luminous perimeter glow** ([MinervaEdgeGlow]) hugging the device's physical
///   rounded screen corners in Minerva's violet/indigo/cyan palette, reactive to voice loudness,
///   thinking cadence, wake-word mode and mute state.
/// - **Zero window, card, sheet or border container**: only a whisper-soft bottom atmospheric
///   gradient so the holographic shader and floating status/transcript stay crisp even over bright apps.
/// - Clean dismissal via tap-anywhere-outside, swipe-down, system Back, close button, or smart
///   post-speech auto-fade that cancels immediately if the user asks a follow-up.
class AssistOverlayScreen extends StatefulWidget {
  const AssistOverlayScreen({
    super.key,
    required this.sessions,
    this.primaryHostId,
    required this.cornerRadii,
    required this.onToggleMic,
    required this.onConfirmOwner,
    this.onCancelListening,
    required this.onExpand,
    required this.onDismiss,
    this.autoDismissDelay = const Duration(seconds: 5),
  });

  static const edgeGlowKey = ValueKey('assist-edge-glow');
  static const orbKey = ValueKey('assist-presence-orb');
  static const dismissAreaKey = ValueKey('assist-dismiss-area');
  static const expandButtonKey = ValueKey('assist-expand-button');
  static const closeButtonKey = ValueKey('assist-close-button');
  static const confirmOwnerKey = ValueKey('assist-confirm-owner');
  static const cancelListeningKey = ValueKey('assist-cancel-listening');
  static const setupButtonKey = ValueKey('assist-setup-button');

  final List<RemoteHostSession> sessions;

  /// Optional explicit primary host ID to prioritize over fallback hosts.
  final String? primaryHostId;

  /// Hardware screen corner radii reported by Android 12+ (`BorderRadius.zero` falls back to
  /// a subtle phone corner curve).
  final BorderRadius cornerRadii;

  final VoidCallback onToggleMic;
  final VoidCallback onConfirmOwner;
  final VoidCallback? onCancelListening;
  final VoidCallback onExpand;
  final VoidCallback onDismiss;
  final Duration autoDismissDelay;

  @override
  State<AssistOverlayScreen> createState() => _AssistOverlayScreenState();
}

class _AssistOverlayScreenState extends State<AssistOverlayScreen>
    with SingleTickerProviderStateMixin {
  /// Idle fallback signal when no computer has been paired yet.
  final _unpairedSignal = PresenceSignal();

  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
    reverseDuration: const Duration(milliseconds: 200),
  );

  bool _dismissing = false;
  bool _hasSpokenInSession = false;
  PresenceMode _lastMode = PresenceMode.idle;
  double _dragOffset = 0;

  Timer? _autoDismissTimer;
  Timer? _followupWatch;

  @override
  void initState() {
    super.initState();
    unawaited(_reveal.forward());
  }

  @override
  void dispose() {
    _cancelAutoDismiss();
    _reveal.dispose();
    _unpairedSignal.dispose();
    super.dispose();
  }

  void _cancelAutoDismiss() {
    _autoDismissTimer?.cancel();
    _autoDismissTimer = null;
    _followupWatch?.cancel();
    _followupWatch = null;
  }

  void _scheduleAutoDismiss(PresenceSignal signal) {
    _cancelAutoDismiss();
    if (_dismissing || widget.autoDismissDelay <= Duration.zero) return;
    _autoDismissTimer = Timer(widget.autoDismissDelay, () {
      _autoDismissTimer = null;
      _followupWatch?.cancel();
      _followupWatch = null;
      if (!mounted || _dismissing) return;
      if (signal.level > 0.08 || signal.mode != PresenceMode.idle) return;
      unawaited(_triggerDismiss());
    });
    _followupWatch = Timer.periodic(const Duration(milliseconds: 180), (_) {
      if (!mounted || _dismissing) {
        _cancelAutoDismiss();
        return;
      }
      if (signal.level > 0.08 || signal.mode != PresenceMode.idle) {
        _cancelAutoDismiss();
      }
    });
  }

  void _trackAutoDismiss(RemoteHostSession? primary, PresenceSignal signal) {
    final a = primary?.assistant;
    final effectiveMode = a == null
        ? PresenceMode.idle
        : (a.isSpeaking ? PresenceMode.speaking : a.presence.mode);
    final prev = _lastMode;
    _lastMode = effectiveMode;

    if (effectiveMode == PresenceMode.speaking) {
      _hasSpokenInSession = true;
      _cancelAutoDismiss();
    } else if (effectiveMode == PresenceMode.thinking || effectiveMode == PresenceMode.listening) {
      _cancelAutoDismiss();
    } else if (_hasSpokenInSession &&
        prev == PresenceMode.speaking &&
        effectiveMode == PresenceMode.idle &&
        a != null &&
        a.ready &&
        !a.micMuted &&
        a.error == null) {
      _scheduleAutoDismiss(signal);
    }
  }

  Future<void> _triggerDismiss() async {
    if (_dismissing) return;
    _dismissing = true;
    _cancelAutoDismiss();
    try {
      await _reveal.reverse();
    } catch (_) {
      // Widget may already be disposing.
    }
    if (mounted) widget.onDismiss();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (_dismissing) return;
    _cancelAutoDismiss();
    final next = (_dragOffset + details.delta.dy).clamp(0.0, 220.0);
    if (next != _dragOffset) {
      setState(() => _dragOffset = next);
    }
  }

  void _onDragEnd(DragEndDetails details) {
    if (_dismissing) return;
    final velocity = details.primaryVelocity ?? 0;
    if (_dragOffset > 72 || velocity > 550) {
      unawaited(_triggerDismiss());
    } else if (_dragOffset > 0) {
      setState(() => _dragOffset = 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[
      assistantNameSetting,
      for (final s in widget.sessions) ...[
        s.assistant,
        s.assistant.presence,
        s.assistant.projects,
      ],
    ];
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_triggerDismiss());
      },
      child: ListenableBuilder(
        listenable: Listenable.merge(listenables),
        builder: (context, _) {
          final primary = AssistOverlayBridge.selectPrimarySession(
            widget.sessions,
            primaryHostId: widget.primaryHostId,
          );
          final a = primary?.assistant;
          final signal = a?.presence ?? _unpairedSignal;
          _trackAutoDismiss(primary, signal);

          final l = AppLocalizations.of(context);
          final primaryReady = a != null && a.ready;
          final readySessions = [for (final s in widget.sessions) if (s.assistant.ready) s.assistant];
          final anyReady = primaryReady || readySessions.isNotEmpty;
          final allMicMuted = primaryReady ? a.micMuted : (anyReady && readySessions.every((r) => r.micMuted));
          final allMuted = primaryReady ? a.muted : (anyReady && readySessions.every((r) => r.muted));
          final anyForeign = readySessions.any((r) => r.foreignVoice);
          final anyCanCancel = readySessions.any((r) => r.foreignVoice || r.canCancelListening);
          final name = a?.assistantName ?? assistantNameSetting.value;
          final hostTag = widget.sessions.length > 1 ? primary?.config.name : null;

          final statusText = _statusLabel(
            l: l,
            paired: widget.sessions.isNotEmpty,
            ready: anyReady,
            muted: allMuted,
            micMuted: allMicMuted,
            wake: a?.wakeActive == true,
            mode: a == null ? PresenceMode.idle : (a.isSpeaking ? PresenceMode.speaking : a.presence.mode),
            name: name,
          );
          final detailText = _detailLine(
            paired: widget.sessions.isNotEmpty,
            ready: anyReady,
            error: a?.error,
            activity: a?.activity ?? '',
            lastHeard: a?.lastHeard ?? '',
            linkNote: anyReady ? '' : (a?.linkNote ?? ''),
          );

          final dragFade = (1.0 - _dragOffset / 240.0).clamp(0.25, 1.0);

          return AnimatedBuilder(
            animation: _reveal,
            builder: (context, child) {
              final ease = Curves.easeOutCubic.transform(_reveal.value);
              final opacity = (ease * dragFade).clamp(0.0, 1.0);
              final slideY = (1.0 - ease) * 28.0 + _dragOffset;

              return Stack(
                fit: StackFit.expand,
                children: [
                  // Full-screen tap-outside & swipe-down dismiss area over the real phone screen.
                  Positioned.fill(
                    child: GestureDetector(
                      key: AssistOverlayScreen.dismissAreaKey,
                      behavior: HitTestBehavior.opaque,
                      onTap: () => unawaited(_triggerDismiss()),
                      onVerticalDragUpdate: _onDragUpdate,
                      onVerticalDragEnd: _onDragEnd,
                      // Whisper-soft bottom-only atmospheric gradient so the hologram and text pop
                      // over bright apps without ever looking like a card, sheet or window.
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            stops: const [0.0, 0.48, 0.74, 1.0],
                            colors: [
                              Colors.transparent,
                              Colors.transparent,
                              const Color(0xFF04020A).withValues(alpha: 0.34 * opacity),
                              const Color(0xFF04020A).withValues(alpha: 0.78 * opacity),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Full-screen luminous Minerva perimeter glow hugging the phone's rounded corners.
                  Positioned.fill(
                    child: IgnorePointer(
                      child: MinervaEdgeGlow(
                        key: AssistOverlayScreen.edgeGlowKey,
                        signal: signal,
                        cornerRadii: widget.cornerRadii,
                        opacity: opacity,
                      ),
                    ),
                  ),

                  // Frameless bottom composition: floating transcript/status + real Minerva shader.
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: Transform.translate(
                      offset: Offset(0, slideY),
                      child: Opacity(
                        opacity: opacity,
                        child: SafeArea(
                          top: false,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (detailText != null) ...[
                                  Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 12),
                                    child: Text(
                                      detailText.text,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: detailText.color,
                                        fontSize: 15,
                                        height: 1.32,
                                        fontWeight: FontWeight.w500,
                                        fontStyle: detailText.italic ? FontStyle.italic : FontStyle.normal,
                                        shadows: const [
                                          Shadow(color: Color(0xD8000000), blurRadius: 12, offset: Offset(0, 1)),
                                          Shadow(color: Color(0x99000000), blurRadius: 4),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                ],

                                // Subtle floating status line (no pill/card box).
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _StatusDot(color: _accentFor(
                                      muted: allMuted,
                                      micMuted: allMicMuted,
                                      wake: a?.wakeActive == true,
                                      mode: a == null
                                          ? PresenceMode.idle
                                          : (a.isSpeaking ? PresenceMode.speaking : a.presence.mode),
                                    )),
                                    const SizedBox(width: 7),
                                    Flexible(
                                      child: Text(
                                        hostTag == null ? statusText : '$statusText · $hostTag',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: allMicMuted
                                              ? kPresenceMicMutedNote
                                              : Colors.white.withValues(alpha: 0.86),
                                          fontSize: 13,
                                          fontWeight: FontWeight.w500,
                                          letterSpacing: 0.2,
                                          shadows: const [
                                            Shadow(color: Color(0xCC000000), blurRadius: 10, offset: Offset(0, 1)),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),

                                if (anyForeign || (anyCanCancel && widget.onCancelListening != null)) ...[
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      if (anyForeign)
                                        _FloatingActionChip(
                                          key: AssistOverlayScreen.confirmOwnerKey,
                                          icon: Icons.fingerprint_rounded,
                                          label: l.confirmOwnerButton,
                                          accent: kPresenceWakeAccent2,
                                          onTap: () {
                                            _cancelAutoDismiss();
                                            unawaited(HapticFeedback.selectionClick());
                                            widget.onConfirmOwner();
                                          },
                                        ),
                                      if (anyCanCancel && widget.onCancelListening != null)
                                        _FloatingActionChip(
                                          key: AssistOverlayScreen.cancelListeningKey,
                                          icon: Icons.close_rounded,
                                          label: l.cancel,
                                          accent: const Color(0xFFFF6B76),
                                          onTap: () {
                                            _cancelAutoDismiss();
                                            unawaited(HapticFeedback.selectionClick());
                                            widget.onCancelListening!();
                                          },
                                        ),
                                    ],
                                  ),
                                ] else if (widget.sessions.isEmpty) ...[
                                  const SizedBox(height: 10),
                                  _FloatingActionChip(
                                    key: AssistOverlayScreen.setupButtonKey,
                                    icon: Icons.open_in_full_rounded,
                                    label: l.assistOpenApp(name),
                                    accent: kPresenceAccent,
                                    onTap: () {
                                      _cancelAutoDismiss();
                                      unawaited(HapticFeedback.selectionClick());
                                      widget.onExpand();
                                    },
                                  ),
                                ],

                                const SizedBox(height: 2),

                                // Real Minerva holographic shader orb flanked by whisper-quiet controls.
                                SizedBox(
                                  height: 232,
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment: CrossAxisAlignment.center,
                                    children: [
                                      _SubtleIconButton(
                                        key: AssistOverlayScreen.expandButtonKey,
                                        icon: Icons.open_in_full_rounded,
                                        tooltip: l.assistOpenApp(name),
                                        onTap: () {
                                          _cancelAutoDismiss();
                                          unawaited(HapticFeedback.selectionClick());
                                          widget.onExpand();
                                        },
                                      ),
                                      const SizedBox(width: 6),
                                      GestureDetector(
                                        key: AssistOverlayScreen.orbKey,
                                        behavior: HitTestBehavior.opaque,
                                        onTap: anyReady
                                            ? () {
                                                _cancelAutoDismiss();
                                                unawaited(HapticFeedback.selectionClick());
                                                widget.onToggleMic();
                                              }
                                            : null,
                                        onVerticalDragUpdate: _onDragUpdate,
                                        onVerticalDragEnd: _onDragEnd,
                                        child: SizedBox.square(
                                          dimension: 232,
                                          child: Stack(
                                            alignment: Alignment.center,
                                            children: [
                                              // Soft radial contrast halo (no edge) so the translucent
                                              // hologram stays luminous even over pure white apps.
                                              IgnorePointer(
                                                child: DecoratedBox(
                                                  decoration: BoxDecoration(
                                                    shape: BoxShape.circle,
                                                    gradient: RadialGradient(
                                                      stops: const [0.0, 0.58, 1.0],
                                                      colors: [
                                                        const Color(0xFF05020C).withValues(alpha: 0.52),
                                                        const Color(0xFF05020C).withValues(alpha: 0.24),
                                                        Colors.transparent,
                                                      ],
                                                    ),
                                                  ),
                                                  child: const SizedBox.expand(),
                                                ),
                                              ),
                                              // Minerva's real FragmentShader HUD on a transparent backdrop.
                                              PresenceView(
                                                signal: signal,
                                                compact: false,
                                                background: Colors.transparent,
                                              ),
                                              if (allMicMuted)
                                                Positioned(
                                                  bottom: 18,
                                                  child: Icon(
                                                    Icons.mic_off_rounded,
                                                    size: 18,
                                                    color: kPresenceMicMutedNote.withValues(alpha: 0.92),
                                                    shadows: const [
                                                      Shadow(color: Color(0xCC000000), blurRadius: 8),
                                                    ],
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      _SubtleIconButton(
                                        key: AssistOverlayScreen.closeButtonKey,
                                        icon: Icons.close_rounded,
                                        tooltip: l.close,
                                        onTap: () {
                                          unawaited(HapticFeedback.selectionClick());
                                          unawaited(_triggerDismiss());
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }

  static Color _accentFor({
    required bool muted,
    required bool micMuted,
    required bool wake,
    required PresenceMode mode,
  }) {
    if (muted) return kPresenceMutedAccent;
    if (micMuted) return kPresenceMicMutedAccent;
    if (wake) return kPresenceWakeAccent2;
    return switch (mode) {
      PresenceMode.listening => kPresenceAccent2,
      PresenceMode.thinking || PresenceMode.speaking || PresenceMode.idle => kPresenceAccent,
    };
  }

  static String _statusLabel({
    required AppLocalizations l,
    required bool paired,
    required bool ready,
    required bool muted,
    required bool micMuted,
    required bool wake,
    required PresenceMode mode,
    required String name,
  }) {
    if (!paired) return name;
    if (!ready) return l.remoteConnecting;
    if (muted) return l.micMuted;
    if (micMuted) return l.micOffTap;
    if (mode == PresenceMode.speaking) return l.remoteMultiSpeaking;
    if (mode == PresenceMode.thinking) return l.activityThinking;
    if (wake) return l.assistSayName(name);
    return l.remoteMultiListening;
  }

  static ({String text, Color color, bool italic})? _detailLine({
    required bool paired,
    required bool ready,
    required String? error,
    required String activity,
    required String lastHeard,
    required String linkNote,
  }) {
    if (!paired) return null;
    if (error != null && error.trim().isNotEmpty) {
      return (text: error.trim(), color: const Color(0xFFFF8A8A), italic: false);
    }
    if (!ready && linkNote.trim().isNotEmpty) {
      return (text: linkNote.trim(), color: Colors.white.withValues(alpha: 0.78), italic: true);
    }
    if (activity.trim().isNotEmpty) {
      return (
        text: activity.trim(),
        color: Color.lerp(Colors.white, kPresenceAccent2, 0.25)!,
        italic: false,
      );
    }
    if (lastHeard.trim().isNotEmpty) {
      return (text: '«${lastHeard.trim()}»', color: Colors.white.withValues(alpha: 0.92), italic: true);
    }
    return null;
  }
}

/// Luminous Gemini/Siri-style animated light aura tracing the entire physical screen perimeter
/// and its rounded glass corners in Minerva's violet/indigo/cyan palette.
///
/// Reacts live to [PresenceSignal]: breathes wider with voice loudness (`level`), spins smoothly
/// faster while thinking, and cross-fades palette tints for wake-word blue, mic-muted amber, and
/// output-muted red.
class MinervaEdgeGlow extends StatefulWidget {
  const MinervaEdgeGlow({
    super.key,
    required this.signal,
    required this.cornerRadii,
    this.opacity = 1.0,
  });

  final PresenceSignal signal;
  final BorderRadius cornerRadii;
  final double opacity;

  /// Fallback corner radius (logical dp) on Android versions/emulators that don't expose
  /// hardware `RoundedCorner` insets.
  static const double fallbackCornerRadius = 28.0;

  @override
  State<MinervaEdgeGlow> createState() => _MinervaEdgeGlowState();
}

class _MinervaEdgeGlowState extends State<MinervaEdgeGlow> with SingleTickerProviderStateMixin {
  static const _wrap = 2000 * math.pi;

  late final Ticker _ticker;
  Duration? _lastStamp;

  double _phase = 0;
  double _level = 0;
  double _energy = 0;
  double _wake = 0;
  double _micMuted = 0;
  double _muted = 0;

  final _repaint = _GlowClock();

  @override
  void initState() {
    super.initState();
    _wake = widget.signal.wake ? 1 : 0;
    _micMuted = widget.signal.micMuted ? 1 : 0;
    _muted = widget.signal.muted ? 1 : 0;
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled && !_ticker.isActive) {
      _lastStamp = null;
      _ticker.start();
    } else if (!enabled && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    final prev = _lastStamp;
    _lastStamp = elapsed;
    final dt = prev == null ? 0.016 : ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, 0.08);
    final s = widget.signal;

    final wakeTarget = s.wake ? 1.0 : 0.0;
    final micMutedTarget = s.micMuted ? 1.0 : 0.0;
    final mutedTarget = s.muted ? 1.0 : 0.0;
    final tintK = 1 - math.exp(-dt / 0.28);
    _wake += (wakeTarget - _wake) * tintK;
    _micMuted += (micMutedTarget - _micMuted) * tintK;
    _muted += (mutedTarget - _muted) * tintK;

    final levelTarget = s.level.clamp(0.0, 1.0);
    final levelK = 1 - math.exp(-dt / (levelTarget > _level ? 0.06 : 0.22));
    _level += (levelTarget - _level) * levelK;

    final modeBoost = switch (s.mode) {
      PresenceMode.thinking => 0.42 + 0.25 * s.activity,
      PresenceMode.speaking => 0.30,
      PresenceMode.listening => 0.16,
      PresenceMode.idle => 0.0,
    };
    final energyTarget = (modeBoost + 0.85 * _level).clamp(0.0, 1.0);
    _energy += (energyTarget - _energy) * (1 - math.exp(-dt / 0.18));

    final speed = 0.55 +
        (s.mode == PresenceMode.thinking ? 1.25 : 0.0) +
        (s.mode == PresenceMode.speaking ? 0.55 : 0.0) +
        0.9 * _level;
    _phase = (_phase + dt * speed) % _wrap;
    _repaint.tick();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: CustomPaint(
          isComplex: true,
          willChange: true,
          painter: _MinervaEdgeGlowPainter(
            repaint: _repaint,
            cornerRadii: widget.cornerRadii,
            opacity: widget.opacity,
            phase: () => _phase,
            energy: () => _energy,
            wake: () => _wake,
            micMuted: () => _micMuted,
            muted: () => _muted,
          ),
        ),
      );
}

class _GlowClock extends ChangeNotifier {
  void tick() => notifyListeners();
}

class _MinervaEdgeGlowPainter extends CustomPainter {
  _MinervaEdgeGlowPainter({
    required super.repaint,
    required this.cornerRadii,
    required this.opacity,
    required this.phase,
    required this.energy,
    required this.wake,
    required this.micMuted,
    required this.muted,
  });

  final BorderRadius cornerRadii;
  final double opacity;
  final double Function() phase;
  final double Function() energy;
  final double Function() wake;
  final double Function() micMuted;
  final double Function() muted;

  static const _indigo = Color(0xFF6366F1);
  static const _deepIndigo = Color(0xFF4F46E5);
  static const _orchid = Color(0xFFC084FC);
  static const _mutedAmberDeep = Color(0xFFB45309);

  Color _tint(Color base, {required Color wakeTo, required Color micMutedTo, required Color mutedTo}) {
    final w = wake();
    final mm = micMuted();
    final m = muted();
    var c = w <= 0.001 ? base : Color.lerp(base, wakeTo, w)!;
    if (mm > 0.001) c = Color.lerp(c, micMutedTo, mm)!;
    if (m > 0.001) c = Color.lerp(c, mutedTo, m)!;
    return c;
  }

  List<Color> _palette({double alpha = 1.0, double whiten = 0.0}) {
    final c0 = _tint(
      kPresenceAccent,
      wakeTo: kPresenceWakeAccent,
      micMutedTo: kPresenceMicMutedAccent,
      mutedTo: kPresenceMutedAccent,
    );
    final c1 = _tint(
      _indigo,
      wakeTo: const Color(0xFF2563EB),
      micMutedTo: _mutedAmberDeep,
      mutedTo: const Color(0xFFD92626),
    );
    final c2 = _tint(
      kPresenceAccent2,
      wakeTo: kPresenceWakeAccent2,
      micMutedTo: kPresenceMicMutedAccent2,
      mutedTo: kPresenceMutedAccent2,
    );
    final c3 = _tint(
      _orchid,
      wakeTo: const Color(0xFF818CF8),
      micMutedTo: kPresenceMicMutedNote,
      mutedTo: const Color(0xFFFF5252),
    );
    final c4 = _tint(
      _deepIndigo,
      wakeTo: const Color(0xFF1D4ED8),
      micMutedTo: kPresenceMicMutedAccent2,
      mutedTo: const Color(0xFFB91C1C),
    );
    Color shape(Color c) {
      final lit = whiten > 0 ? Color.lerp(c, Colors.white, whiten)! : c;
      return lit.withValues(alpha: alpha.clamp(0.0, 1.0));
    }

    final s0 = shape(c0);
    return [s0, shape(c1), shape(c2), shape(c3), shape(c4), s0];
  }

  RRect _screenRRect(Size size) {
    final rect = Offset.zero & size;
    final hasNativeCorners = cornerRadii != BorderRadius.zero;
    final maxR = size.shortestSide * 0.5;
    Radius clampRadius(Radius r) => Radius.elliptical(
          r.x.clamp(0.0, maxR),
          r.y.clamp(0.0, maxR),
        );
    if (!hasNativeCorners) {
      final r = Radius.circular(math.min(MinervaEdgeGlow.fallbackCornerRadius, maxR));
      return RRect.fromRectAndRadius(rect, r);
    }
    return RRect.fromRectAndCorners(
      rect,
      topLeft: clampRadius(cornerRadii.topLeft),
      topRight: clampRadius(cornerRadii.topRight),
      bottomRight: clampRadius(cornerRadii.bottomRight),
      bottomLeft: clampRadius(cornerRadii.bottomLeft),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || opacity <= 0.004) return;
    final rect = Offset.zero & size;
    final outer = _screenRRect(size);
    final p = phase();
    final e = energy();
    final breathe = 0.5 + 0.5 * math.sin(p * 1.3);
    // Slightly gentler perimeter aura when mic is muted so active listening stands out.
    final muteDamp = 1.0 - 0.28 * micMuted();
    final master = (opacity * muteDamp).clamp(0.0, 1.0);

    canvas.save();
    // Clip strictly inside the physical rounded glass boundary so all blur glows inward.
    canvas.clipRRect(outer);

    const stops = [0.0, 0.20, 0.44, 0.66, 0.84, 1.0];

    // 1. Wide atmospheric inner bloom around all four screen edges.
    final outerShader = SweepGradient(
      colors: _palette(alpha: (0.30 + 0.22 * e + 0.04 * breathe) * master),
      stops: stops,
      transform: GradientRotation(p),
    ).createShader(rect);
    canvas.drawRRect(
      outer,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 22.0 + 16.0 * e + 3.0 * breathe
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 20.0 + 10.0 * e)
        ..shader = outerShader,
    );

    // 2. Mid iridescent light ribbon (counter-drifting phase for silky depth).
    final midShader = SweepGradient(
      colors: _palette(alpha: (0.52 + 0.26 * e) * master, whiten: 0.12),
      stops: stops,
      transform: GradientRotation(-p * 0.65 + 1.1),
    ).createShader(rect);
    canvas.drawRRect(
      outer.deflate(0.8),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8.5 + 5.5 * e
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 7.0 + 3.5 * e)
        ..shader = midShader,
    );

    // 3. Crisp fiber-optic bezel rim hugging the screen edge & rounded corners.
    final rimShader = SweepGradient(
      colors: _palette(alpha: (0.72 + 0.24 * e) * master, whiten: 0.36),
      stops: stops,
      transform: GradientRotation(p * 1.15),
    ).createShader(rect);
    canvas.drawRRect(
      outer.deflate(1.1),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2 + 1.2 * e
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.4)
        ..shader = rimShader,
    );

    // 4. Soft ambient bottom-edge glow harmonizing the perimeter light with the orb.
    final bottomCenter = Offset(size.width * 0.5, size.height);
    final bottomRadius = size.width * 0.72;
    final bottomColor = _tint(
      kPresenceAccent,
      wakeTo: kPresenceWakeAccent,
      micMutedTo: kPresenceMicMutedAccent,
      mutedTo: kPresenceMutedAccent,
    );
    canvas.drawCircle(
      bottomCenter,
      bottomRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            bottomColor.withValues(alpha: (0.16 + 0.10 * e) * master),
            bottomColor.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 1.0],
        ).createShader(Rect.fromCircle(center: bottomCenter, radius: bottomRadius)),
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(_MinervaEdgeGlowPainter old) =>
      old.cornerRadii != cornerRadii || old.opacity != opacity;
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color,
          boxShadow: [
            BoxShadow(color: color.withValues(alpha: 0.7), blurRadius: 8, spreadRadius: 1),
          ],
        ),
      );
}

class _SubtleIconButton extends StatelessWidget {
  const _SubtleIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            splashColor: kPresenceAccent.withValues(alpha: 0.25),
            child: Ink(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.black.withValues(alpha: 0.26),
              ),
              child: Icon(
                icon,
                size: 19,
                color: Colors.white.withValues(alpha: 0.78),
              ),
            ),
          ),
        ),
      );
}

class _FloatingActionChip extends StatelessWidget {
  const _FloatingActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(20),
          child: Ink(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              color: Colors.black.withValues(alpha: 0.42),
              border: Border.all(color: accent.withValues(alpha: 0.55)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15, color: accent),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}
