import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'presence_fallback_painter.dart';
import 'presence_signal.dart';

/// Default HUD accent: violet. Minerva's own side of the palette (the core,
/// her voice).
const Color kPresenceAccent = Color(0xFFA87CFF);

/// Second accent: ice blue. The "input" side of the palette (the user's voice,
/// data being worked on).
const Color kPresenceAccent2 = Color(0xFF4FD8FF);

/// Accent the presence fades to while the Mac output is muted.
const Color kPresenceMutedAccent = Color(0xFFFF2A2A);

/// What the second accent fades to while the Mac output is muted.
const Color kPresenceMutedAccent2 = Color(0xFFFF6A3C);

/// Accent the presence fades to while only the microphone is muted (Minerva still speaks): warm
/// gold-amber, far from the output-muted red/orange-red (the Mac can't be heard, a different
/// state), the normal violet / ice blue and the wake blue.
const Color kPresenceMicMutedAccent = Color(0xFFFFC23D);

/// What the second (input) accent fades to while only the microphone is muted: dim bronze,
/// quieting the ice-blue input aura while keeping Minerva's voice core alive.
const Color kPresenceMicMutedAccent2 = Color(0xFF8A6D3B);

/// Icon and text of the mic-muted signs (the status bar note, the overlay orb's badge): light
/// amber, as the orb's tint.
const Color kPresenceMicMutedNote = Color(0xFFFFD27A);

/// Accent the presence fades to while wake word mode is on.
const Color kPresenceWakeAccent = Color(0xFF3D7BFF);

/// What the second accent fades to while wake word mode is on.
const Color kPresenceWakeAccent2 = Color(0xFF6FA8FF);

/// What the accents flash to when Minerva hears her name (the wake word cue): near white with
/// a touch of the second accent, apart from every steady tint.
const Color kPresenceCueAccent = Color(0xFFE8FBFF);

/// The voice gauge (the HUD's bracket arcs after an utterance): the owner's voice in the second
/// accent, the user's side of the palette; unsure in a pale lilac; another voice in the muted
/// orange, apart from the red of the muted mic.
const Color kPresenceVoiceOwner = kPresenceAccent2;
const Color kPresenceVoiceUnsure = Color(0xFFE2D6FF);
const Color kPresenceVoiceForeign = kPresenceMutedAccent2;

/// Colour of the running background workers: amber, apart from both accents
/// and the muted reds, so a worker's ring never reads as part of the idle orb.
/// shaders/presence.frag has it as WORK.
const Color kPresenceWorkerAccent = Color(0xFFFFAE42);

/// Near-black background used behind the full-window presence.
const Color kPresenceBackground = Color(0xFF040206);

/// Per-frame values shared by the shader and fallback painters.
class PresenceFrame extends ChangeNotifier {
  /// [time] and [spin] wrap here, so they keep float precision however long
  /// the app runs. A wrap is seamless for every `sin(x * k)` whose `k` has at
  /// most three decimals (see the shader's header).
  static const double wrap = 2000 * math.pi;

  /// Most rings around the shell, one per running background worker (see
  /// [PresenceSignal.maxWorkers]); with no worker there is no ring.
  /// (The three fixed gyroscope orbits with comets that used to circle the
  /// shell are gone: they read as workers that did not exist.)
  static const int workerRings = PresenceSignal.maxWorkers;

  // Per worker ring: resting tilt and heading, and how fast (radians a second)
  // and which way its satellite goes. The headings step by the golden section
  // of a half turn (an ellipse looks the same turned half a turn), so however
  // many rings are lit their ellipses point every way, and the tilts take
  // turns between flat and steep; the rings all precess together, so they
  // stay spread.
  static final List<double> _workerTilt = [for (var k = 0; k < workerRings; k++) 0.55 + 0.6 * ((0.2 + k * 0.382) % 1)];
  static final List<double> _workerYaw = [for (var k = 0; k < workerRings; k++) 0.9 + k * 1.2];
  static const List<double> _workerSpeed = [0.45, -0.5, 0.55, -0.45, 0.5, -0.55, 0.45, -0.5];

  /// Radius of worker ring [k] at rest, in shell radii: spread over the band
  /// between the shell and the spectrum bars, the first ring mid-band and the
  /// next ones in the gaps.
  static double workerRadius(int k, {required bool compact}) {
    final f = (0.5 + k * 0.618) % 1;
    return compact ? 1.10 + 0.32 * f : 1.13 + 0.44 * f;
  }

  /// Which way the satellite of worker ring [k] goes around it (1 or -1).
  static double workerDirection(int k) => _workerSpeed[k].sign;

  double time = 0;
  double spin = 0;
  double level = 0;
  double activity = 0;
  final Float32List bands = Float32List(PresenceSignal.bandCount);

  /// Cross-fade weights for idle, listening, thinking, speaking (sum = 1).
  final Float32List state = Float32List(4)..[0] = 1;

  /// Mute blend, 0 (normal accent) .. 1 (muted red), eased over time.
  double muted = 0;

  /// Mic-only mute blend, 0 (normal accent) .. 1 (amber), eased over time; under [muted].
  double micMuted = 0;

  /// Wake word blend, 0 (normal accent) .. 1 (blue), eased over time; under [muted].
  double wake = 0;

  /// The wake word cue: 1 when Minerva hears her name, fading to 0; over [wake], under [muted].
  double cue = 0;

  /// Rows of the shell's rotation matrix (view space -> the shell's own).
  final Float64List rotation = Float64List(9);

  /// The inverse of the HUD plane's 2x2 screen projection (rows for the
  /// plane's two coordinates).
  final Float64List hudInverse = Float64List(4);

  /// Per worker ring, two unit vectors spanning its plane (6 values: u.xyz,
  /// v.xyz), turned so the worker's satellite sits at `-u`.
  final Float64List workerBasis = Float64List(workerRings * 6);

  /// The voice gauge: how far the bracket arcs are filled (0..1, a third per arc, rising from 0
  /// after each utterance), how visible it is (0..1, eased) and its colour.
  double voice = 0;
  double voiceShow = 0;
  Color voiceColor = kPresenceVoiceUnsure;

  /// The gauge's colour for [confidence] (see [PresenceSignal.voiceConfidence]).
  static Color voiceColorFor(double confidence) => confidence >= 2 / 3
      ? kPresenceVoiceOwner
      : confidence >= 1 / 3
          ? kPresenceVoiceUnsure
          : kPresenceVoiceForeign;

  /// Per worker ring, the inverse of its plane's 2x2 screen projection (4
  /// values, as [hudInverse]).
  final Float64List workerInverse = Float64List(workerRings * 4);

  /// Per worker ring, how much its worker is there (0..1, eased): 0 means no
  /// ring.
  final Float64List work = Float64List(workerRings);

  /// Per worker ring, the flare of a worker that just ended (1, fading to 0).
  final Float64List done = Float64List(workerRings);

  /// Per worker ring, its size relative to [workerRadius]: a new ring grows
  /// out of the shell, and one that ended widens as it fades.
  final Float64List workerScale = Float64List(workerRings)..fillRange(0, workerRings, 1);

  /// [accent] blended toward [kPresenceWakeAccent] by [wake], [kPresenceCueAccent] by [cue],
  /// [kPresenceMicMutedAccent] by [micMuted], and [kPresenceMutedAccent] by [muted].
  Color tint(Color accent) {
    var base = wake <= 0 ? accent : Color.lerp(accent, kPresenceWakeAccent, wake)!;
    if (cue > 0) base = Color.lerp(base, kPresenceCueAccent, 0.85 * cue)!;
    if (micMuted > 0) base = Color.lerp(base, kPresenceMicMutedAccent, micMuted)!;
    return muted <= 0 ? base : Color.lerp(base, kPresenceMutedAccent, muted)!;
  }

  /// [kPresenceAccent2] blended toward its wake word, cue, mic-muted and output-muted colors.
  Color get tint2 {
    var base = wake <= 0 ? kPresenceAccent2 : Color.lerp(kPresenceAccent2, kPresenceWakeAccent2, wake)!;
    if (cue > 0) base = Color.lerp(base, kPresenceCueAccent, 0.85 * cue)!;
    if (micMuted > 0) base = Color.lerp(base, kPresenceMicMutedAccent2, micMuted)!;
    return muted <= 0 ? base : Color.lerp(base, kPresenceMutedAccent2, muted)!;
  }

  /// Advances the clock by [dt] seconds, [spinRate] times faster for [spin],
  /// and recomputes the orientation of every moving part. All trigonometry
  /// that is constant across a frame happens here, once, not per pixel.
  void advance(double dt, double spinRate) {
    time = (time + dt) % wrap;
    spin = (spin + dt * spinRate) % wrap;

    // The shell turns around its own axis, its north pole leaning to the viewer.
    final pitch = 0.40 + 0.08 * math.sin(time * 0.11);
    final yaw = time * 0.05 + spin * 0.03;
    final cp = math.cos(pitch), sp = math.sin(pitch);
    final cy = math.cos(yaw), sy = math.sin(yaw);
    rotation
      ..[0] = cy
      ..[1] = sy * sp
      ..[2] = -sy * cp
      ..[3] = 0
      ..[4] = cp
      ..[5] = sp
      ..[6] = sy
      ..[7] = -cy * sp
      ..[8] = cy * cp;

    for (var k = 0; k < workerRings; k++) {
      _plane(
        workerBasis,
        workerInverse,
        k,
        tilt: _workerTilt[k] + 0.12 * math.sin(spin * 0.019 * (k % 4 + 1) + k * 1.7),
        heading: _workerYaw[k] + time * 0.03 + spin * 0.04 + 0.06 * math.sin(time * 0.013 * (k % 3 + 1) + k),
        phase: time * _workerSpeed[k],
      );
    }

    // The HUD plane leans a little, and the lean slowly travels around.
    const lean = 0.30;
    final around = time * 0.07;
    final nx = math.sin(lean) * math.cos(around);
    final ny = math.sin(lean) * math.sin(around);
    final nz = math.cos(lean);
    // u = screen x projected onto the plane (so angles keep a fixed origin).
    final ul = math.sqrt(1 - nx * nx);
    final ux = (1 - nx * nx) / ul, uy = -nx * ny / ul, uz = -nx * nz / ul;
    final vx = ny * uz - nz * uy, vy = nz * ux - nx * uz;
    final det = ux * vy - vx * uy;
    hudInverse
      ..[0] = vy / det
      ..[1] = -vx / det
      ..[2] = -uy / det
      ..[3] = ux / det;
  }

  /// Writes plane [i]'s basis and inverse projection into [basis] and
  /// [inverse], for a ring tilted [tilt] away from the viewer, its axis
  /// heading [heading] and its own angle turned by [phase].
  static void _plane(
    Float64List basis,
    Float64List inverse,
    int i, {
    required double tilt,
    required double heading,
    required double phase,
  }) {
    final st = math.sin(tilt), ct = math.cos(tilt);
    final sh = math.sin(heading), ch = math.cos(heading);
    // u0 is the line where the ring's plane crosses the screen, v0 the
    // direction that leans away from it; (u, v) is that pair turned by the
    // phase.
    final c = math.cos(phase), s = math.sin(phase);
    final ux = sh * c + ct * ch * s, uy = -ch * c + ct * sh * s, uz = -st * s;
    final vx = -sh * s + ct * ch * c, vy = ch * s + ct * sh * c, vz = -st * c;
    basis
      ..[i * 6] = ux
      ..[i * 6 + 1] = uy
      ..[i * 6 + 2] = uz
      ..[i * 6 + 3] = vx
      ..[i * 6 + 4] = vy
      ..[i * 6 + 5] = vz;
    // det = the plane normal's z = cos(tilt), never near zero by construction.
    inverse
      ..[i * 4] = vy / ct
      ..[i * 4 + 1] = -vx / ct
      ..[i * 4 + 2] = -uy / ct
      ..[i * 4 + 3] = ux / ct;
  }

  void markDirty() => notifyListeners();
}

/// The app's "face": a full-window audio-reactive HUD animation, or a small
/// orb when [compact] is true. Driven by [signal].
///
/// It is on screen all day, so it is built to be cheap: it paints only a
/// square around the orb, and redraws at [calmFps] ([compactCalmFps] for the
/// small orb) while nothing happens and at [activeFps] while there is voice,
/// thinking or a transition. It stops entirely while an ancestor [TickerMode]
/// is disabled.
class PresenceView extends StatefulWidget {
  const PresenceView({
    super.key,
    required this.signal,
    this.compact = false,
    this.accent = kPresenceAccent,
    this.compactSize = 36,
    this.background = kPresenceBackground,
  });

  final PresenceSignal signal;
  final bool compact;
  final Color accent;

  /// Painted behind the full orb (not the compact one).
  final Color background;

  /// Orb diameter in logical pixels when [compact] is true.
  final double compactSize;

  static const String shaderAsset = 'shaders/presence.frag';

  /// Frames per second while the orb is calm (idle, or listening in silence).
  static const int calmFps = 30;

  /// The same for the small orb: its slow motion covers under a pixel a frame
  /// at this rate, and a frame costs the same however small the orb is.
  static const int compactCalmFps = 20;

  /// Frames per second while there is voice, thinking, speaking or a fade.
  static const int activeFps = 60;

  /// Side of the square the full orb is painted in, as a fraction of the
  /// shortest side of the view. The shell's radius is 0.19 of that square.
  static const double fullExtent = 0.8;

  /// The square the orb is painted in, for a view of [size].
  static Rect orbRect(Size size, {required bool compact}) {
    final side = size.shortestSide * (compact ? 1.0 : fullExtent);
    return Rect.fromCenter(
      center: size.center(Offset.zero),
      width: side,
      height: side,
    );
  }

  static Future<ui.FragmentProgram>? _program;

  /// Overrides how the fragment program is loaded (tests use it to force the
  /// fallback path).
  @visibleForTesting
  static Future<ui.FragmentProgram> Function()? debugProgramLoader;

  /// Drops the cached program so the next view loads it again.
  @visibleForTesting
  static void debugResetProgramCache() => _program = null;

  /// Loads the shader once per process; every view shares the result.
  static Future<ui.FragmentProgram> loadProgram() {
    return _program ??= Future.sync(
      debugProgramLoader ?? () => ui.FragmentProgram.fromAsset(shaderAsset),
    );
  }

  @override
  State<PresenceView> createState() => _PresenceViewState();
}

enum _RenderPath { loading, shader, fallback }

class _PresenceViewState extends State<PresenceView> {
  // Seconds for a state cross-fade to get ~63% of the way.
  static const double _fadeTau = 0.28;

  // Seconds for the muted color fade to get ~63% of the way.
  static const double _muteTau = 0.3;

  // Seconds (~63%) for a worker's ring to come, to go, and for the flare of
  // a worker that ended to fade.
  static const double _workRiseTau = 0.3;
  static const double _workFallTau = 0.6;
  static const double _doneTau = 0.5;

  // A new worker's ring grows from this fraction of its size (out of the
  // shell); one that ended widens by this fraction as it fades.
  static const double _workBirthScale = 0.72;
  static const double _workEndSpread = 0.12;
  // The voice gauge stays this long after an utterance, its arcs filling in
  // _voiceFillTau and the whole of it coming and going in _voiceInTau and
  // _voiceOutTau.
  /// The wake word cue fades this fast (a flash, then gone in about a second).
  static const double _cueTau = 0.25;

  static const double _voiceHold = 6.0;
  static const double _voiceFillTau = 0.35;
  static const double _voiceInTau = 0.12;
  static const double _voiceOutTau = 0.6;

  // The timer that asks for the next frame fires this long before the frame
  // is due, so the request lands before that display refresh, not after it.
  static const int _leadMicros = 4000;

  final PresenceFrame _frame = PresenceFrame();
  ui.FragmentShader? _shader;
  _RenderPath _path = _RenderPath.loading;

  // The frame loop: a timer waits out the frame interval, then one frame
  // callback draws. Unlike a Ticker it never asks for a frame it will not
  // draw (a Ticker would run the pipeline at the display's 120 Hz).
  bool _running = false;
  bool _busy = true;
  Timer? _timer;
  int? _frameCallback;
  Duration? _lastStamp;

  // The signal's per-ring count of ended workers, as last seen.
  final List<int> _workerEnds = List.filled(PresenceFrame.workerRings, 0);

  // The signal's count of judged utterances, as last seen, and how long ago
  // the last one was (seconds; past the hold, nothing is shown).
  int _voiceSeq = 0;
  double _voiceAge = double.infinity;

  // The signal's count of wake word cues, as last seen.
  int _cueSeq = 0;

  @override
  void initState() {
    super.initState();
    _frame.state
      ..fillRange(0, 4, 0)
      ..[widget.signal.mode.index] = 1;
    _frame.muted = widget.signal.muted ? 1 : 0;
    _frame.micMuted = widget.signal.micMuted ? 1 : 0;
    _frame.wake = widget.signal.wake ? 1 : 0;
    for (var i = 0; i < PresenceFrame.workerRings; i++) {
      _frame.work[i] = widget.signal.workerOn(i) ? 1 : 0;
      _workerEnds[i] = widget.signal.workerEnds(i);
    }
    _voiceSeq = widget.signal.voiceSeq;
    _cueSeq = widget.signal.cueSeq;
    _frame.advance(0, 0);
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Muted tickers (the window is hidden) stop the orb too.
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled == _running) return;
    _running = enabled;
    if (enabled) {
      _lastStamp = null;
      _requestFrame();
    } else {
      _cancelPending();
    }
  }

  Future<void> _load() async {
    ui.FragmentShader? created;
    try {
      final program = await PresenceView.loadProgram();
      final shader = created = program.fragmentShader();
      // Throws if the compiled shader's uniform layout does not match ours.
      shader.setFloat(_ShaderPainter.floatCount - 1, 0);
      if (!mounted) {
        shader.dispose();
        return;
      }
      setState(() {
        _shader = shader;
        _path = _RenderPath.shader;
      });
    } catch (error) {
      created?.dispose();
      // Expected in environments without the compiled shader (tests, some
      // renderers): log and draw the Canvas fallback instead of crashing.
      debugPrint(
        'presence: ${PresenceView.shaderAsset} unavailable ($error); '
        'using the CustomPainter fallback',
      );
      if (mounted) setState(() => _path = _RenderPath.fallback);
    }
  }

  void _requestFrame() {
    _frameCallback ??= SchedulerBinding.instance.scheduleFrameCallback(
      _onFrame,
    );
  }

  void _cancelPending() {
    _timer?.cancel();
    _timer = null;
    final id = _frameCallback;
    if (id != null) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _frameCallback = null;
  }

  void _onFrame(Duration stamp) {
    _frameCallback = null;
    if (!mounted || !_running) return;
    final last = _lastStamp;
    final dt = last == null
        ? 0.0
        : math.min((stamp - last).inMicroseconds / 1e6, 0.1);
    _lastStamp = stamp;
    _advance(dt);
    final fps = _busy
        ? PresenceView.activeFps
        : widget.compact
        ? PresenceView.compactCalmFps
        : PresenceView.calmFps;
    _timer = Timer(
      Duration(microseconds: 1000000 ~/ fps - _leadMicros),
      _requestFrame,
    );
  }

  void _advance(double dt) {
    final signal = widget.signal..tick();

    // Cross-fade state weights toward the current mode (exponential approach,
    // so a mode change mid-fade blends smoothly from wherever we are).
    final k = 1 - math.exp(-dt / _fadeTau);
    final target = signal.mode.index;
    final w = _frame.state;
    var sum = 0.0;
    for (var i = 0; i < 4; i++) {
      w[i] += ((i == target ? 1.0 : 0.0) - w[i]) * k;
      sum += w[i];
    }
    if (sum > 0) {
      for (var i = 0; i < 4; i++) {
        w[i] /= sum;
      }
    }

    final mutedTarget = signal.muted ? 1.0 : 0.0;
    _frame.muted +=
        (mutedTarget - _frame.muted) * (1 - math.exp(-dt / _muteTau));
    if ((_frame.muted - mutedTarget).abs() < 1e-3) _frame.muted = mutedTarget;
    final micMutedTarget = signal.micMuted ? 1.0 : 0.0;
    _frame.micMuted +=
        (micMutedTarget - _frame.micMuted) * (1 - math.exp(-dt / _muteTau));
    if ((_frame.micMuted - micMutedTarget).abs() < 1e-3) _frame.micMuted = micMutedTarget;
    final wakeTarget = signal.wake ? 1.0 : 0.0;
    _frame.wake += (wakeTarget - _frame.wake) * (1 - math.exp(-dt / _muteTau));
    if ((_frame.wake - wakeTarget).abs() < 1e-3) _frame.wake = wakeTarget;

    // The wake word cue: a flash of the accents and a swell of the orb, fading at once.
    if (signal.cueSeq != _cueSeq) {
      _cueSeq = signal.cueSeq;
      _frame.cue = 1;
    } else if (_frame.cue > 0) {
      _frame.cue *= math.exp(-dt / _cueTau);
      if (_frame.cue < 0.01) _frame.cue = 0;
    }

    final react = w[1] + w[3];
    _frame
      ..level = math.max(signal.level, 0.6 * _frame.cue)
      ..activity = signal.activity
      // Integrated rotation phase, so speeding up never makes anything jump.
      // Resting (idle, or listening in silence) turns slowly; speaking is
      // about 5x faster and thinking 13x to 17x, more with a loud voice.
      ..advance(
        dt,
        1.0 +
            0.3 * w[1] +
            4.0 * w[3] +
            12.0 * w[2] +
            4.0 * w[2] * signal.activity +
            5.0 * react * signal.level,
      );
    _frame.bands.setAll(0, signal.bands);

    // Background workers: each one has a ring, which grows out of the shell
    // when it starts and flares, widens and fades when it ends.
    var settling = false;
    for (var i = 0; i < PresenceFrame.workerRings; i++) {
      final on = signal.workerOn(i) ? 1.0 : 0.0;
      final tau = on > _frame.work[i] ? _workRiseTau : _workFallTau;
      _frame.work[i] += (on - _frame.work[i]) * (1 - math.exp(-dt / tau));
      if ((_frame.work[i] - on).abs() < 1e-3) _frame.work[i] = on;
      final ends = signal.workerEnds(i);
      if (ends != _workerEnds[i]) {
        _workerEnds[i] = ends;
        _frame.done[i] = 1;
      } else if (_frame.done[i] > 0) {
        _frame.done[i] *= math.exp(-dt / _doneTau);
        if (_frame.done[i] < 1e-3) _frame.done[i] = 0;
      }
      final work = _frame.work[i];
      _frame.workerScale[i] = on > 0 ? _workBirthScale + (1 - _workBirthScale) * work : 1 + _workEndSpread * (1 - work);
      settling = settling || _frame.work[i] != on || _frame.done[i] > 0;
    }

    // The voice gauge: shown again after each utterance, filling from empty.
    if (signal.voiceSeq != _voiceSeq) {
      _voiceSeq = signal.voiceSeq;
      _voiceAge = 0;
      _frame
        ..voice = 0
        ..voiceColor = PresenceFrame.voiceColorFor(signal.voiceConfidence);
    } else {
      _voiceAge += dt;
    }
    final showing = _voiceAge < _voiceHold;
    final showTarget = showing ? 1.0 : 0.0;
    _frame.voiceShow += (showTarget - _frame.voiceShow) *
        (1 - math.exp(-dt / (showing ? _voiceInTau : _voiceOutTau)));
    if ((_frame.voiceShow - showTarget).abs() < 1e-3) _frame.voiceShow = showTarget;
    if (showing) {
      final fill = signal.voiceConfidence;
      _frame.voice += (fill - _frame.voice) * (1 - math.exp(-dt / _voiceFillTau));
      if ((_frame.voice - fill).abs() < 1e-3) _frame.voice = fill;
      settling = settling || _frame.voice != fill || _frame.voiceShow != 1;
    } else {
      settling = settling || _frame.voiceShow > 0;
    }

    // Calm = settled in idle or listening, in silence. Anything else moves
    // fast enough to deserve the higher frame rate.
    _busy =
        w[target] < 0.985 ||
        target >= PresenceMode.thinking.index ||
        signal.level > 0.02 ||
        _frame.muted != mutedTarget ||
        _frame.micMuted != micMutedTarget ||
        _frame.wake != wakeTarget ||
        _frame.cue > 0 ||
        settling;
    _frame.markDirty();
  }

  @override
  void dispose() {
    _cancelPending();
    _shader?.dispose();
    _frame.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final CustomPainter painter = switch (_path) {
      _RenderPath.shader => _ShaderPainter(
        frame: _frame,
        shader: _shader!,
        accent: widget.accent,
        compact: widget.compact,
        background: widget.background,
        pixelRatio: MediaQuery.devicePixelRatioOf(context),
      ),
      _RenderPath.fallback => PresenceFallbackPainter(
        frame: _frame,
        accent: widget.accent,
        compact: widget.compact,
        background: widget.background,
      ),
      _RenderPath.loading => _BackgroundPainter(compact: widget.compact, background: widget.background),
    };
    final paint = RepaintBoundary(
      child: CustomPaint(painter: painter, isComplex: true, willChange: true),
    );
    if (widget.compact) {
      return SizedBox.square(dimension: widget.compactSize, child: paint);
    }
    return SizedBox.expand(child: paint);
  }
}

class _ShaderPainter extends CustomPainter {
  _ShaderPainter({
    required this.frame,
    required this.shader,
    required this.accent,
    required this.compact,
    required this.background,
    required this.pixelRatio,
  }) : super(repaint: frame);

  /// Number of float uniforms in shaders/presence.frag.
  static const int floatCount = 141;

  final PresenceFrame frame;
  final ui.FragmentShader shader;
  final Color accent;
  final bool compact;
  final Color background;
  final double pixelRatio;

  final Paint _paint = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    if (!compact && background.a > 0) {
      canvas.drawRect(Offset.zero & size, Paint()..color = background);
    }
    // Only the square around the orb runs the shader.
    final rect = PresenceView.orbRect(size, compact: compact);
    final b = frame.bands;
    final s = frame.state;
    final accent = frame.tint(this.accent);
    final accent2 = frame.tint2;
    var i = 0;
    void put(double v) => shader.setFloat(i++, v);
    put(frame.time);
    put(rect.left);
    put(rect.top);
    put(rect.width);
    put(pixelRatio);
    put(frame.level);
    for (var n = 0; n < 8; n++) {
      put(b[n]);
    }
    for (var n = 0; n < 4; n++) {
      put(s[n]);
    }
    put(accent.r);
    put(accent.g);
    put(accent.b);
    put(accent2.r);
    put(accent2.g);
    put(accent2.b);
    put(frame.spin);
    put(frame.activity);
    put(compact ? 1 : (background.a < 1 ? -1 : 0));
    for (var n = 0; n < 9; n++) {
      put(frame.rotation[n]);
    }
    for (var n = 0; n < 4; n++) {
      put(frame.hudInverse[n]);
    }
    // Worker rings: inverse projections, then depth and satellite, then state.
    const k = PresenceFrame.workerRings;
    for (var r = 0; r < k; r++) {
      for (var n = 0; n < 4; n++) {
        put(frame.workerInverse[r * 4 + n]);
      }
    }
    for (var r = 0; r < k; r++) {
      // The z of the plane's two basis vectors, and the satellite's direction
      // on screen (-u, times the radius in the shader).
      put(frame.workerBasis[r * 6 + 2]);
      put(frame.workerBasis[r * 6 + 5]);
      put(frame.workerBasis[r * 6]);
      put(frame.workerBasis[r * 6 + 1]);
    }
    for (var r = 0; r < k; r++) {
      put(frame.work[r]);
      put(frame.done[r]);
      put(PresenceFrame.workerRadius(r, compact: compact) * frame.workerScale[r]);
      put(PresenceFrame.workerDirection(r));
    }
    put(frame.voice);
    put(frame.voiceShow);
    final vc = frame.voiceColor;
    put(vc.r);
    put(vc.g);
    put(vc.b);
    assert(i == floatCount);
    canvas.drawRect(rect, _paint..shader = shader);
  }

  @override
  bool shouldRepaint(_ShaderPainter old) =>
      old.shader != shader ||
      old.accent != accent ||
      old.compact != compact ||
      old.background != background ||
      old.pixelRatio != pixelRatio ||
      old.frame != frame;
}

class _BackgroundPainter extends CustomPainter {
  const _BackgroundPainter({required this.compact, required this.background});

  final bool compact;
  final Color background;

  @override
  void paint(Canvas canvas, Size size) {
    if (compact || background.a == 0) return;
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
  }

  @override
  bool shouldRepaint(_BackgroundPainter old) => old.compact != compact || old.background != background;
}
