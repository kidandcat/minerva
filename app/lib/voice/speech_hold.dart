import 'dart:async';

/// A sentence of a reply that waits to be spoken: the turn ([generation]) it belongs to, its
/// text and the language it is spoken in (null: the brain's).
typedef HeldSentence = ({int generation, String text, String? lang});

/// With the wake word mode on, other people are talking around the Mac: Minerva does not start
/// talking over them. A reply that is ready while somebody speaks waits until they stop (and
/// [silence] goes by without anyone starting again), [cap] at most, and is then spoken in order
/// ([release]). Only the start waits: once her voice is out, sentences go straight to it, and
/// talking over it stops it as before (`WakeWord.interrupts`).
class SpeechHold {
  SpeechHold({
    required this.release,
    this.silence = const Duration(milliseconds: 600),
    this.cap = const Duration(seconds: 15),
  });

  /// Gets the held sentences, in the order they came, once they may be spoken.
  final void Function(List<HeldSentence> sentences) release;
  final Duration silence;
  final Duration cap;

  final _sentences = <HeldSentence>[];
  Timer? _silenceTimer;
  Timer? _capTimer;

  /// Whether a sentence ready to be spoken must wait: the wake word mode is on, somebody is
  /// speaking and Minerva is not (nor is the turn answered on Telegram).
  static bool waits({
    required bool wakeActive,
    required bool userSpeaking,
    required bool speaking,
    required bool telegram,
  }) =>
      wakeActive && userSpeaking && !speaking && !telegram;

  /// Some sentence is waiting.
  bool get holding => _sentences.isNotEmpty;

  /// Holds a sentence (after those already held). The first one starts the [cap].
  void add(int generation, String text, {String? lang}) {
    if (_sentences.isEmpty) _capTimer = Timer(cap, _release);
    _sentences.add((generation: generation, text: text, lang: lang));
  }

  /// Somebody started talking: the silence has to begin again.
  void userStarted() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
  }

  /// Nobody is talking any more: what is held goes out after [silence].
  void userStopped() {
    if (!holding) return;
    _silenceTimer?.cancel();
    _silenceTimer = Timer(silence, _release);
  }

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
