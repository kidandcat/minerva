import 'dart:async';
import 'dart:math' as math;

/// A sentence of a reply that waits to be spoken: the turn ([generation]) it belongs to, its
/// text and the language it is spoken in (null: the brain's).
typedef HeldSentence = ({int generation, String text, String? lang});

/// Prevents Minerva from starting to talk over somebody who is already speaking.
///
/// A reply that is ready while somebody speaks waits until they stop (and [silence] — or a
/// randomized CSMA/CD backoff in `[mutedSilenceMin, mutedSilenceMax]` when retrying after an
/// interruption / while the mic is muted — goes by without anyone starting again) — [cap] at most
/// unless held uncapped (mic muted) — and is then spoken in order ([release]).
///
/// Using a randomized backoff (3–6 s by default) instead of a fixed delay prevents multiple
/// Minervas in the same room from synchronizing and interrupting each other in a loop.
class SpeechHold {
  SpeechHold({
    required this.release,
    this.silence = const Duration(milliseconds: 600),
    Duration? mutedSilence,
    this.mutedSilenceMin = defaultMinBackoff,
    this.mutedSilenceMax = defaultMaxBackoff,
    this.cap = const Duration(seconds: 15),
    this.random,
  }) : _fixedMutedSilence = mutedSilence;

  /// Default CSMA/CD randomized backoff bounds (3 to 6 seconds) before retrying speech.
  static const defaultMinBackoff = Duration(seconds: 3);
  static const defaultMaxBackoff = Duration(seconds: 6);

  static final _defaultRandom = math.Random();

  /// Picks a uniformly distributed random duration in [[min], [max]] (inclusive in ms).
  static Duration randomBackoff({
    Duration min = defaultMinBackoff,
    Duration max = defaultMaxBackoff,
    math.Random? random,
  }) {
    final lo = min.inMilliseconds;
    final hi = max.inMilliseconds;
    if (hi <= lo) return min;
    final rng = random ?? _defaultRandom;
    return Duration(milliseconds: lo + rng.nextInt(hi - lo + 1));
  }

  /// Gets the held sentences, in the order they came, once they may be spoken.
  final void Function(List<HeldSentence> sentences) release;
  final Duration silence;
  final Duration mutedSilenceMin;
  final Duration mutedSilenceMax;
  final Duration cap;

  final Duration? _fixedMutedSilence;
  final math.Random? random;

  /// Fixed override when supplied (tests), else null (randomized in `[mutedSilenceMin, mutedSilenceMax]`).
  Duration? get fixedMutedSilence => _fixedMutedSilence;

  /// Samples the next retry wait: fixed override if configured, otherwise random in
  /// `[mutedSilenceMin, mutedSilenceMax]`.
  Duration nextMutedSilence() =>
      _fixedMutedSilence ?? randomBackoff(min: mutedSilenceMin, max: mutedSilenceMax, random: random);

  final _sentences = <HeldSentence>[];
  Timer? _silenceTimer;
  Timer? _capTimer;

  /// Whether a sentence ready to be spoken must wait before starting playback:
  /// - somebody is already speaking (`userSpeaking`, regardless of wake-word or mic-mute mode), or
  /// - mic-muted polite mode is still inside the post-speech backoff window (`recentlySpoke`),
  /// while Minerva is not already speaking and the turn is not answered on Telegram.
  static bool waits({
    required bool wakeActive,
    bool micMuted = false,
    required bool userSpeaking,
    bool recentlySpoke = false,
    required bool speaking,
    required bool telegram,
  }) =>
      !speaking && !telegram && (userSpeaking || (micMuted && recentlySpoke));

  /// Some sentence is waiting.
  bool get holding => _sentences.isNotEmpty;

  /// Held sentences currently waiting to be spoken, in order.
  List<HeldSentence> get pending => List.unmodifiable(_sentences);

  /// Holds a sentence (after those already held). When [capped] is true (default), the first one
  /// starts the [cap] timer; when false (mic muted), Minerva waits for genuine silence.
  void add(int generation, String text, {String? lang, bool capped = true}) {
    if (_sentences.isEmpty && capped) _capTimer = Timer(cap, _release);
    _sentences.add((generation: generation, text: text, lang: lang));
  }

  /// Somebody started talking: the silence has to begin again.
  void userStarted() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
  }

  /// Nobody is talking any more: what is held goes out after [wait], or [nextMutedSilence()] when
  /// [muted] is true, else [silence].
  void userStopped({bool muted = false, Duration? wait}) {
    if (!holding) return;
    _silenceTimer?.cancel();
    _silenceTimer = Timer(wait ?? (muted ? nextMutedSilence() : silence), _release);
  }

  /// Releases everything held right away (e.g. when unmuting the microphone).
  void flush() => _release();

  /// Drops what is held (the turn was stopped or another one began).
  void clear() {
    _cancelTimers();
    _sentences.clear();
  }

  void _release() {
    _cancelTimers();
    if (_sentences.isEmpty) return;
    final out = List<HeldSentence>.of(_sentences);
    _sentences.clear();
    release(out);
  }

  void _cancelTimers() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _capTimer?.cancel();
    _capTimer = null;
  }
}
