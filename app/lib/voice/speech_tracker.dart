import 'speaker.dart';

/// Snapshot of what was heard vs. what was cut off when playback was interrupted.
typedef InterruptedSpeech = ({
  String said,
  String unsaid,
  DateTime at,
});

class _ScheduledChunk {
  _ScheduledChunk({
    required this.text,
    required this.start,
    required this.end,
  });

  final String text;
  DateTime start;
  DateTime end;
}

/// Tracks what the assistant actually played over the speaker vs. what remained queued, paused,
/// synthesizing, or held when the user interrupted (barge-in).
///
/// On interruption ([captureInterruption]), computes the heard prefix (`said`) and the remaining
/// unheard text (`unsaid`) across:
///   1. Currently playing / queued audio chunks (estimating progress inside the active chunk by
///      elapsed playback time over chunk duration, shifted cleanly across pause/resume windows).
///   2. Synthesized chunks buffered while paused (`onPausedChunk`).
///   3. Sentences sent to TTS synthesis (`onQueuedForTts`) whose audio has not arrived yet.
///   4. Sentences still held in `SpeechHold` or streaming in the partial sentence buffer.
///
/// The resulting note ([takeContextNote]) is consumed once on the next user turn (or expires after
/// [ttl]) so the model knows what the user missed and never repeats it in a loop.
class SpeechTracker {
  SpeechTracker({
    DateTime Function()? now,
    this.ttl = const Duration(minutes: 2),
    this.minSpokenFraction = 0.12,
    this.maxUnsaidFraction = 0.90,
    this.maxSaidChars = 120,
    this.maxUnsaidChars = 500,
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  /// How long an interrupted note remains relevant if no user turn arrives.
  final Duration ttl;

  /// Below this fraction of a chunk's duration (e.g. audio buffer latency / first syllable),
  /// treat the entire sentence as unsaid so the model does not assume the user caught it.
  final double minSpokenFraction;

  /// At or above this fraction of a chunk's duration (trailing silence / last syllable), treat
  /// the sentence as completely heard.
  final double maxUnsaidFraction;

  /// Maximum characters kept in the `said` tail and `unsaid` body of the compact note.
  final int maxSaidChars;
  final int maxUnsaidChars;

  final _synthesizing = <String>[];
  final _paused = <String>[];
  final _playing = <_ScheduledChunk>[];
  DateTime? _pausedAt;

  InterruptedSpeech? _pending;

  /// Pending interrupted speech waiting for the next user turn, or null if none or expired.
  InterruptedSpeech? get pending {
    final p = _pending;
    if (p == null) return null;
    if (_now().difference(p.at) > ttl) {
      _pending = null;
      return null;
    }
    return p;
  }

  /// True when any sentence of the current turn is synthesizing, paused, or queued on playback.
  bool get hasActiveSpeech => _synthesizing.isNotEmpty || _paused.isNotEmpty || _playing.isNotEmpty;

  /// Records a sentence dispatched to TTS synthesis.
  void onQueuedForTts(String text) {
    final clean = Speaker.cleanForSpeech(text);
    if (clean.isNotEmpty) _synthesizing.add(clean);
  }

  /// Records a synthesized chunk that arrived while playback is paused (not yet sent to `_play`).
  void onPausedChunk(String text) {
    final clean = Speaker.cleanForSpeech(text);
    _removeFirst(_synthesizing, clean);
    if (clean.isNotEmpty) _paused.add(clean);
  }

  /// Records a synthesized chunk sent to audio playback with its audio [duration].
  /// [fromPaused] indicates it was drained from the paused buffer rather than fresh from TTS.
  void onPlayed(String text, Duration duration, {bool fromPaused = false}) {
    final clean = Speaker.cleanForSpeech(text);
    if (fromPaused) {
      _removeFirst(_paused, clean);
    } else {
      _removeFirst(_synthesizing, clean);
    }
    if (clean.isEmpty) return;

    final t = _now();
    // Prune chunks that finished long ago? Keep them in `_playing` until `onIdle` or `clearActive`
    // so `said` context accurately reflects what the user just heard in this turn.
    final start = (_playing.isNotEmpty && _playing.last.end.isAfter(t)) ? _playing.last.end : t;
    final dur = duration < Duration.zero ? Duration.zero : duration;
    _playing.add(_ScheduledChunk(text: clean, start: start, end: start.add(dur)));
  }

  /// Playback was paused (e.g. room voice while mic muted): freeze elapsed playback time.
  void onPaused() {
    _pausedAt ??= _now();
  }

  /// Playback resumed: shift remaining chunk timelines forward by the paused duration.
  void onResumed() {
    final pausedAt = _pausedAt;
    if (pausedAt == null) return;
    _pausedAt = null;
    final delta = _now().difference(pausedAt);
    if (delta <= Duration.zero) return;
    for (final chunk in _playing) {
      if (chunk.end.isAfter(pausedAt)) {
        chunk.start = chunk.start.add(delta);
        chunk.end = chunk.end.add(delta);
      }
    }
  }

  /// The audio engine finished draining playback normally (no interruption).
  void onIdle() {
    if (_pausedAt != null) return;
    _playing.clear();
  }

  /// Clears active turn tracking without creating a pending interruption note.
  void clearActive() {
    _synthesizing.clear();
    _paused.clear();
    _playing.clear();
    _pausedAt = null;
  }

  /// Clears any pending interruption note (e.g. on dispose or explicit reset).
  void clearPending() {
    _pending = null;
  }

  /// Captures what was said vs. unsaid at the moment of interruption and clears active queues.
  /// Returns the captured snapshot (also stored in [pending]), or null if nothing remained unsaid.
  InterruptedSpeech? captureInterruption({
    Iterable<String> heldSentences = const [],
    String partialSentence = '',
  }) {
    final cutAt = _pausedAt ?? _now();
    final saidParts = <String>[];
    final unsaidParts = <String>[];

    for (final chunk in _playing) {
      if (!chunk.end.isAfter(cutAt)) {
        saidParts.add(chunk.text);
      } else if (!chunk.start.isBefore(cutAt)) {
        unsaidParts.add(chunk.text);
      } else {
        final totalUs = chunk.end.difference(chunk.start).inMicroseconds;
        final playedUs = cutAt.difference(chunk.start).inMicroseconds;
        final fraction = totalUs <= 0 ? 1.0 : (playedUs / totalUs).clamp(0.0, 1.0);
        if (fraction < minSpokenFraction) {
          unsaidParts.add(chunk.text);
        } else if (fraction >= maxUnsaidFraction) {
          saidParts.add(chunk.text);
        } else {
          final words = chunk.text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
          final spokenCount = (words.length * fraction).floor().clamp(0, words.length);
          if (spokenCount == 0) {
            unsaidParts.add(chunk.text);
          } else if (spokenCount >= words.length) {
            saidParts.add(chunk.text);
          } else {
            saidParts.add(words.take(spokenCount).join(' '));
            unsaidParts.add(words.skip(spokenCount).join(' '));
          }
        }
      }
    }

    for (final text in _paused) {
      if (text.isNotEmpty) unsaidParts.add(text);
    }
    for (final text in _synthesizing) {
      if (text.isNotEmpty) unsaidParts.add(text);
    }
    for (final raw in heldSentences) {
      final clean = Speaker.cleanForSpeech(raw);
      if (clean.isNotEmpty) unsaidParts.add(clean);
    }
    final cleanPartial = Speaker.cleanForSpeech(partialSentence);
    if (cleanPartial.isNotEmpty) unsaidParts.add(cleanPartial);

    clearActive();

    final unsaid = _normalize(unsaidParts.join(' '));
    if (unsaid.isEmpty) {
      return null;
    }
    final said = _normalize(saidParts.join(' '));
    final snapshot = (
      said: _clipTail(said, maxSaidChars),
      unsaid: _clipHead(unsaid, maxUnsaidChars),
      at: cutAt,
    );
    _pending = snapshot;
    return snapshot;
  }

  /// Formats and consumes the pending interruption note for the next user turn, returning null
  /// when nothing was interrupted or the note has expired past [ttl].
  String? takeContextNote() {
    final p = pending;
    _pending = null;
    if (p == null) return null;
    final unsaid = _escape(p.unsaid);
    if (p.said.isEmpty) {
      return '[interrupted before speaking; unsaid: "$unsaid"]';
    }
    final said = _escape(p.said);
    return '[interrupted while speaking after "$said"; unsaid: "$unsaid"]';
  }

  static void _removeFirst(List<String> list, String value) {
    if (list.isEmpty) return;
    final idx = list.indexOf(value);
    if (idx >= 0) {
      list.removeAt(idx);
    } else {
      list.removeAt(0);
    }
  }

  static String _normalize(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _escape(String s) => s.replaceAll('"', "'");

  static String _clipHead(String s, int maxChars) {
    if (s.length <= maxChars) return s;
    return '${s.substring(0, maxChars - 1).trimRight()}…';
  }

  static String _clipTail(String s, int maxChars) {
    if (s.length <= maxChars) return s;
    return '…${s.substring(s.length - (maxChars - 1)).trimLeft()}';
  }
}
