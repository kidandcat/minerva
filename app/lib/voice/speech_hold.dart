import 'dart:async';

/// A sentence of a reply that waits to be spoken: the turn ([generation]) it belongs to, its
/// text and the language it is spoken in (null: the brain's).
typedef HeldSentence = ({int generation, String text, String? lang});

/// With the wake word mode on or the microphone muted, other people may be talking around the Mac:
/// Minerva does not start talking over them. A reply that is ready while somebody speaks waits
/// until they stop (and [silence] — or [mutedSilence] while the mic is muted — goes by without
/// anyone starting again) — [cap] at most unless held uncapped (mic muted) — and is then spoken
/// in order ([release]). Only the start waits: once her voice is out, sentences go straight to it,
/// and talking over it either stops it (`WakeWord.interrupts`) or pauses and resumes it while the
/// mic is muted.
class SpeechHold {
  SpeechHold({
    required this.release,
    this.silence = const Duration(milliseconds: 600),
    this.mutedSilence = const Duration(milliseconds: 1800),
    this.cap = const Duration(seconds: 15),
  });

  /// Gets the held sentences, in the order they came, once they may be spoken.
  final void Function(List<HeldSentence> sentences) release;
  final Duration silence;
  final Duration mutedSilence;
  final Duration cap;

  final _sentences = <HeldSentence>[];
  Timer? _silenceTimer;
  Timer? _capTimer;

  /// Whether a sentence ready to be spoken must wait: wake word mode is on with somebody speaking,
  /// or mic-muted polite mode is on with somebody speaking (or having just spoken within
  /// [mutedSilence]), while Minerva is not speaking and the turn is not answered on Telegram.
  static bool waits({
    required bool wakeActive,
    bool micMuted = false,
    required bool userSpeaking,
    bool recentlySpoke = false,
    required bool speaking,
    required bool telegram,
  }) =>
      !speaking && !telegram && ((wakeActive && userSpeaking) || (micMuted && (userSpeaking || recentlySpoke)));

  /// Some sentence is waiting.
  bool get holding => _sentences.isNotEmpty;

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

  /// Nobody is talking any more: what is held goes out after [wait], or [mutedSilence] when
  /// [muted] is true, else [silence].
  void userStopped({bool muted = false, Duration? wait}) {
    if (!holding) return;
    _silenceTimer?.cancel();
    _silenceTimer = Timer(wait ?? (muted ? mutedSilence : silence), _release);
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
