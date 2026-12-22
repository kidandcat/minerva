import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max, min, sqrt;
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import 'noise_floor.dart';
import 'wake_word.dart';

/// Something the listener heard.
sealed class HeardEvent {}

/// The user has been talking continuously for [bargeInSeconds]: enough to interrupt the assistant.
class SpeechStarted extends HeardEvent {}

/// Speaker embedding probed mid-speech (while speech is still ongoing), used to verify whether
/// an incoming voice is authorized before interrupting active playback (barge-in).
class SpeechVoice extends HeardEvent {
  SpeechVoice(this.voice, this.seconds);

  final Float32List voice;
  final double seconds;
}

/// Speech announced with [SpeechStarted] ended without a segment ([Listener.reset] or empty [Listener.flush]): no [Utterance] follows.
class SpeechDropped extends HeardEvent {}

/// A finished utterance (end of turn after [endSilence] of silence) and its transcript (empty
/// when nothing intelligible was recognized, common for one short word).
class Utterance extends HeardEvent {
  Utterance(this.text, this.seconds, this.speechEnd, this.sttDone, {this.voice, this.windows = const []});

  final String text;
  final double seconds;

  /// The speaker embedding of its audio, while speaker identification is on
  /// ([Listener.identifySpeakers]) and it is long enough to tell.
  final Float32List? voice;

  /// The speaker embeddings of its stretches ([Listener.windowSeconds] long, overlapping), when it
  /// is long enough for two: a voice that changes within the utterance shows in them.
  final List<Float32List> windows;

  /// Estimated real end of speech (VAD close minus the end silence) and when STT finished.
  final DateTime speechEnd;
  final DateTime sttDone;
}

/// Voice activity detection + speech recognition (Silero VAD + Parakeet v3 + optional language
/// specialist) in a background isolate.
///
/// Feed it echo-cancelled 16 kHz mic audio with [add]; it emits [SpeechStarted], then [Utterance]
/// or [SpeechDropped]. The same recognizer also transcribes recorded audio ([transcribe]).
/// With a speaker-embedding model ([identifySpeakers]) each utterance carries its voice too,
/// computed in an isolate of its own while the utterance is transcribed, so it adds no latency.
class Listener {
  Listener._(
    this._isolate,
    this._send,
    this._rx,
    this.events,
    this._transcripts,
    this._langReplies,
    this._hwReplies,
    this._flushReplies,
    this._speakerReplies,
    this._inOrder,
    this._speechSeq,
    this._language,
    this._hotwords,
    this._aliasHotwords,
  );

  static const double vadThreshold = 0.55;
  static const double vadMinSpeechSeconds = 0.25;
  static const double endSilence = 0.4;
  static const double bargeInSeconds = 0.3;
  static const double bargeInProbeMinSeconds = 0.55;
  static const double bargeInProbeMaxSeconds = 1.50;

  /// Utterances up to this length use the configured language's specialist model directly when
  /// loaded (Parakeet v3 tends to decode short Spanish words like "Sí" or "Minerva" as English).
  static const double shortSegmentSeconds = 2.2;

  /// Hotword boosting score for primary wake words when decoding with `modified_beam_search`.
  static const double hotwordsScore = 2.0;

  /// Milder hotword boosting score for configured wake-word aliases / variants.
  static const double aliasHotwordsScore = 1.0;

  /// Cap on expanded alias entries sent to STT hotword boosting so beam search stays focused.
  static const int maxAliasHotwords = 24;

  /// Default wake-word variants boosted at decode time on transducer models.
  static const List<String> defaultHotwords = ['Minerva', 'minerva'];

  /// Audio put back before each segment: the VAD starts it late and cuts soft onsets (the "m" of
  /// "Minerva", so Parakeet wrote "Merva", "Nerva" or nothing). 0.3 s fixed most of them in a test
  /// with Spanish voices.
  static const double preRoll = 0.3;

  final Isolate _isolate;
  final SendPort _send;

  /// Where both isolates send what they find.
  final SendPort _rx;
  final Stream<HeardEvent> events;
  final _InOrder _inOrder;
  final _SpeechSeq _speechSeq;

  /// Computes the voices while speaker identification is on.
  Isolate? _speaker;
  final Map<int, Completer<String>> _transcripts;
  int _nextTranscript = 0;
  final Map<int, Completer<void>> _langReplies;
  int _nextLang = 0;
  final Map<int, Completer<void>> _hwReplies;
  int _nextHw = 0;
  final Map<int, Completer<void>> _flushReplies;
  int _nextFlush = 0;
  final StreamController<Map<Object?, Object?>> _speakerReplies;
  String _language;
  List<String> _hotwords;
  List<String> _aliasHotwords;

  /// The currently configured speech recognition language (ISO 639-1).
  String get language => _language;

  /// Currently configured primary hotwords.
  List<String> get hotwords => _hotwords;

  /// Currently configured alias hotwords.
  List<String> get aliasHotwords => _aliasHotwords;

  /// Utterances shorter than this carry no voice (see [Utterance.voice]).
  static const double voiceMinSeconds = 1.0;

  /// The stretches of an utterance judged one by one ([Utterance.windows]): this long, half of
  /// one apart, at most [maxWindows] (spread further apart in a long utterance).
  static const double windowSeconds = 1.5;
  static const int maxWindows = 10;

  /// Minimum active speech inside a 1.5 s stretch before computing a speaker embedding.
  static const double minWindowSpeechSeconds = 0.65;
  static const int _speechFrameSamples = 512;
  static const double _minActiveFrameRms = 0.003;
  static const double _windowActiveRatio = 0.18;

  /// Whether a mid-speech speaker-ID probe should run on [speechRunFrames] (512-sample frames
  /// after Silero VAD began detecting speech). Fires at the barge-in frame (10 ≈ 0.32 s), then
  /// frames 20 and 30 (~0.64 s and ~0.96 s), and every 20 frames (~0.64 s) afterwards.
  static bool shouldProbeAtFrame(int speechRunFrames) {
    final first = (bargeInSeconds * 16000 / _speechFrameSamples).ceil();
    if (speechRunFrames < first) return false;
    if (speechRunFrames == first) return true;
    final sinceFirst = speechRunFrames - first;
    if (sinceFirst <= 20) return sinceFirst % 10 == 0;
    return sinceFirst % 20 == 0;
  }

  /// Where each stretch of an utterance of [length] samples starts: none when it is too short
  /// for two.
  static List<int> windowStarts(int length) {
    final w = (windowSeconds * 16000).round();
    final hop = w ~/ 2;
    if (length < w + hop) return const [];
    final count = ((length - w) / hop).ceil() + 1;
    final n = count > maxWindows ? maxWindows : count;
    // Evenly spread, the first at the start and the last at the end.
    return [for (var i = 0; i < n; i++) ((length - w) * i / (n - 1)).round()];
  }

  static double _frameRms(Float32List samples, int start) {
    var sum = 0.0;
    final end = start + _speechFrameSamples;
    for (var i = start; i < end; i++) {
      final s = samples[i];
      sum += s * s;
    }
    return sqrt(sum / _speechFrameSamples);
  }

  /// Reference speech RMS of an utterance (75th percentile of 512-sample frame RMS), used so
  /// [windowHasSpeech] filters out pauses and low-energy artifacts proportionally to speech level.
  static double speechReferenceRms(Float32List samples) {
    final frames = samples.length ~/ _speechFrameSamples;
    if (frames <= 0) return 0.0;
    final levels = List<double>.generate(
      frames,
      (i) => _frameRms(samples, i * _speechFrameSamples),
      growable: false,
    )..sort();
    return levels[(frames * 3) ~/ 4];
  }

  /// Whether a 1.5 s stretch has enough active speech frames (at least [minWindowSpeechSeconds])
  /// to compute a reliable speaker embedding.
  static bool windowHasSpeech(Float32List window, double referenceRms) {
    final frames = window.length ~/ _speechFrameSamples;
    if (frames <= 0) return false;
    final threshold = max(_minActiveFrameRms, referenceRms * _windowActiveRatio);
    var active = 0;
    for (var i = 0; i < frames; i++) {
      if (_frameRms(window, i * _speechFrameSamples) >= threshold) active++;
    }
    return active * _speechFrameSamples / 16000 >= minWindowSpeechSeconds;
  }

  /// Derives primary and alias STT hotword forms from the configured wake [name] and [aliases].
  static ({List<String> primary, List<String> aliases}) hotwordsFor(
    String name,
    Iterable<String> aliases,
  ) {
    final cleanName = WakeWord.normalizeName(name);
    final primary = <String>[];
    final primarySeen = <String>{};

    void addPrimary(String value) {
      final clean = value.trim();
      if (clean.isEmpty) return;
      if (primarySeen.add(clean)) primary.add(clean);
    }

    String capWords(String value) => value
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .map((w) => '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');

    void addWithVariants(String value, void Function(String) add) {
      add(value);
      add(capWords(value));
      add(value.toLowerCase());
      final folded = WakeWord.fold(value);
      if (folded != value) {
        add(folded);
        add(capWords(folded));
      }
    }

    addWithVariants(cleanName, addPrimary);

    final aliasOut = <String>[];
    final aliasSeen = <String>{};
    for (final raw in WakeWord.normalizeAliases(aliases, excludeName: cleanName)) {
      final letters = WakeWord.fold(raw)
          .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '')
          .replaceAllMapped(RegExp(r'(.)\1+'), (m) => m[1]!);
      if (letters.length < 3) continue;
      for (final candidate in [raw, raw.toLowerCase(), WakeWord.fold(raw)]) {
        final clean = candidate.trim();
        if (clean.isEmpty || primarySeen.contains(clean)) continue;
        if (aliasSeen.add(clean)) {
          aliasOut.add(clean);
          if (aliasOut.length >= maxAliasHotwords) break;
        }
      }
      if (aliasOut.length >= maxAliasHotwords) break;
    }

    return (primary: List.unmodifiable(primary), aliases: List.unmodifiable(aliasOut));
  }

  static Map<String, int> _parseVocab(Iterable<String> tokenLines) {
    final vocab = <String, int>{};
    var fallbackId = 0;
    for (final line in tokenLines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final parts = trimmed.split(RegExp(r'\s+'));
      final token = parts.first;
      if (token.isEmpty) continue;
      final id = parts.length >= 2 ? (int.tryParse(parts.last) ?? fallbackId) : fallbackId;
      vocab.putIfAbsent(token, () => id);
      fallbackId++;
    }
    return vocab;
  }

  static List<String> _encodeTokenSequences(Map<String, int> vocab, Iterable<String> words) {
    final out = <String>[];
    for (final word in words) {
      final clean = word.trim();
      if (clean.isEmpty) continue;
      final target = '\u2581${clean.split(RegExp(r'\s+')).join('\u2581')}';
      final n = target.length;
      final bestCount = List<int?>.filled(n + 1, null)..[n] = 0;
      final bestSum = List<int>.filled(n + 1, 0);
      final bestPieces = List<List<String>?>.filled(n + 1, null)..[n] = const [];

      for (var i = n - 1; i >= 0; i--) {
        for (var end = n; end > i; end--) {
          final tailCount = bestCount[end];
          if (tailCount == null) continue;
          final piece = target.substring(i, end);
          final id = vocab[piece];
          if (id == null) continue;
          final candCount = tailCount + 1;
          final candSum = bestSum[end] + id;
          final curCount = bestCount[i];
          if (curCount == null ||
              candCount < curCount ||
              (candCount == curCount && candSum < bestSum[i])) {
            bestCount[i] = candCount;
            bestSum[i] = candSum;
            bestPieces[i] = [piece, ...bestPieces[end]!];
          }
        }
      }

      final pieces = bestPieces[0];
      if (pieces == null || pieces.isEmpty || !pieces.first.startsWith('\u2581')) continue;
      out.add(pieces.join(' '));
    }
    return out;
  }

  /// Pre-tokenizes [words] against a SentencePiece `tokens.txt` vocabulary so sherpa-onnx can
  /// boost them in `modified_beam_search` without an external BPE model file.
  ///
  /// Uses the fewest tokens possible, breaking ties by lowest token ID sum (which tracks the BPE
  /// merge order in `tokens.txt`) and then longest initial piece.
  static List<String> encodeHotwords(
    Iterable<String> tokenLines,
    Iterable<String> words, {
    double score = hotwordsScore,
  }) {
    final vocab = _parseVocab(tokenLines);
    final scoreSuffix = score.toStringAsFixed(1);
    final seen = <String>{};
    final out = <String>[];
    for (final seq in _encodeTokenSequences(vocab, words)) {
      final entry = '$seq :$scoreSuffix';
      if (seen.add(entry)) out.add(entry);
    }
    return out;
  }

  /// Pre-tokenizes [primary] and [aliases] hotwords against [tokenLines] with separate boost
  /// scores, deduplicating by token sequence so [primary] always wins on collisions.
  static List<String> encodeWeightedHotwords(
    Iterable<String> tokenLines, {
    required Iterable<String> primary,
    Iterable<String> aliases = const [],
    double primaryScore = hotwordsScore,
    double aliasScore = aliasHotwordsScore,
  }) {
    final vocab = _parseVocab(tokenLines);
    final seenSeqs = <String>{};
    final out = <String>[];

    void addAll(Iterable<String> words, double score) {
      final suffix = score.toStringAsFixed(1);
      for (final seq in _encodeTokenSequences(vocab, words)) {
        if (seenSeqs.add(seq)) out.add('$seq :$suffix');
      }
    }

    addAll(primary, primaryScore);
    addAll(aliases, aliasScore);
    return out;
  }

  static final _nonSpanishChars = RegExp(r'[äöåøßãõçêîôûàèìòùœæ]', caseSensitive: false);
  static final _latinWord = RegExp(r"[a-zñ']+");
  static const _foldSpanish = {'á': 'a', 'é': 'e', 'í': 'i', 'ó': 'o', 'ú': 'u', 'ü': 'u'};

  static const _enContractions = {
    "don't", "doesn't", "didn't", "can't", "won't", "isn't", "aren't", "wasn't", "weren't",
    "i'm", "you're", "we're", "they're", "he's", "she's", "it's", "that's", "there's", "what's",
    "i've", "i'll", "let's",
  };

  static const _esWords = {
    'de', 'la', 'que', 'el', 'en', 'y', 'a', 'los', 'del', 'se', 'las', 'por', 'un', 'para',
    'con', 'no', 'una', 'su', 'al', 'lo', 'como', 'mas', 'pero', 'sus', 'le', 'ya', 'o', 'este',
    'si', 'porque', 'esta', 'entre', 'cuando', 'muy', 'sin', 'sobre', 'tambien', 'me', 'hasta',
    'hay', 'donde', 'quien', 'desde', 'todo', 'nos', 'durante', 'todos', 'uno', 'les', 'ni',
    'contra', 'otros', 'ese', 'eso', 'ante', 'ellos', 'e', 'esto', 'mi', 'antes', 'algunos',
    'unos', 'yo', 'otro', 'otras', 'otra', 'tu', 'te', 'ti', 'es', 'son', 'soy', 'era', 'fue',
    'tiene', 'tengo', 'tienes', 'hacer', 'hace', 'hecho', 'puede', 'puedo', 'puedes', 'quiero',
    'quieres', 'vale', 'bueno', 'oye', 'hola', 'mira', 'dime', 'pon', 'abre', 'busca', 'ahora',
    'aqui', 'ahi', 'asi', 'bien', 'mal', 'solo', 'nada', 'algo', 'mucho', 'poco', 'menos',
    'siempre', 'nunca', 'hoy', 'manana', 'ayer', 'claro', 'espera', 'gracias', 'entonces',
    'pues', 'aunque', 'creo', 'sabes', 'ver', 'ir', 'voy', 'vas', 'va', 'vamos', 'van', 'han',
    'he', 'has', 'ha', 'hemos', 'estan', 'estoy', 'estas', 'estaba', 'ser', 'sido', 'verdad',
    'cosa', 'cosas', 'vez', 'veces', 'tiempo', 'dia', 'dias', 'hora', 'horas', 'mejor', 'peor',
    'nuevo', 'nueva', 'mismo', 'misma', 'cada', 'cual', 'quienes', 'cuales', 'cuanto', 'porfa',
    'favor', 'luego', 'despues', 'todavia', 'aun', 'igual', 'tampoco', 'ademas', 'sino',
  };

  static const _enWords = {
    'the', 'be', 'to', 'of', 'and', 'in', 'that', 'have', 'it', 'for', 'not', 'on', 'with', 'he',
    'as', 'you', 'do', 'at', 'this', 'but', 'his', 'by', 'from', 'they', 'we', 'say', 'her',
    'she', 'or', 'an', 'will', 'my', 'one', 'all', 'would', 'there', 'their', 'what', 'so', 'up',
    'out', 'if', 'about', 'who', 'get', 'which', 'go', 'when', 'make', 'can', 'like', 'time',
    'just', 'him', 'know', 'take', 'into', 'year', 'your', 'some', 'could', 'them', 'see',
    'other', 'than', 'then', 'now', 'look', 'only', 'come', 'its', 'over', 'think', 'also',
    'back', 'after', 'use', 'two', 'how', 'our', 'work', 'first', 'well', 'way', 'even', 'new',
    'want', 'because', 'any', 'these', 'give', 'day', 'most', 'us', 'is', 'are', 'was', 'were',
    'been', 'had', 'did', 'does', 'am', 'dont', 'doesnt', 'didnt', 'cant', 'wont', 'im',
    'youre', 'thats', 'ive', 'hes', 'shes', 'theyre', 'isnt', 'arent', 'wasnt', 'werent',
    'should', 'wouldnt', 'couldnt', 'here', 'where', 'why', 'yes', 'yeah', 'nope', 'sure',
    'please', 'thanks', 'thank', 'really', 'actually', 'something', 'nothing', 'everything',
    'anything', 'going', 'doing', 'using', 'getting', 'making', 'trying', 'saying', 'talking',
    'neither', 'never', 'ever', 'much', 'many', 'more', 'less', 'very', 'too', 'still',
    'already', 'always', 'right', 'left', 'down', 'off', 'again', 'another', 'each', 'every',
    'both', 'few', 'same', 'such', 'own', 'uses', 'wants', 'looks', 'makes', 'takes', 'comes',
    'goes', 'knows', 'thinks', 'says', 'gets', 'needs',
  };

  /// Whether [text] is empty or looks decoded in another language (English, Finnish, etc.) rather
  /// than Spanish, so a longer Spanish utterance misdetected by Parakeet v3 falls back to the
  /// Spanish recognizer.
  static bool looksNonSpanish(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return true;
    if (_nonSpanishChars.hasMatch(trimmed)) return true;

    final folded = StringBuffer();
    for (final r in trimmed.toLowerCase().runes) {
      final c = String.fromCharCode(r);
      folded.write(_foldSpanish[c] ?? c);
    }

    final words = <String>[];
    var enContractions = 0;
    var es = 0;
    var en = 0;
    for (final m in _latinWord.allMatches(folded.toString())) {
      final raw = m[0]!;
      final isContraction = _enContractions.contains(raw);
      if (isContraction) enContractions++;
      final w = raw.replaceAll("'", '');
      if (w.isEmpty) continue;
      words.add(w);
      if (_esWords.contains(w) || w.contains('ñ')) es++;
      if (isContraction || _enWords.contains(w)) en++;
    }
    if (words.isEmpty) return false;
    if (enContractions >= 1 && (es == 0 || words.length <= 3)) return true;
    if (en >= 2 && en > es * 1.5) return true;
    if (words.length <= 2 && en >= 1 && es == 0) return true;
    return false;
  }

  static Future<Listener> start({
    required String vadModel,
    required String parakeetDir,
    String language = 'en',
    String? languageModelDir,
    List<String> hotwords = defaultHotwords,
    List<String> aliasHotwords = const [],
  }) async {
    final hw = List<String>.unmodifiable(hotwords);
    final aliasHw = List<String>.unmodifiable(aliasHotwords);
    final rx = ReceivePort();
    final isolate = await Isolate.spawn(_main, [
      rx.sendPort,
      vadModel,
      parakeetDir,
      language,
      languageModelDir,
      hw,
      aliasHw,
    ]);
    final ready = Completer<SendPort>();
    final ctrl = StreamController<HeardEvent>.broadcast();
    final transcripts = <int, Completer<String>>{};
    final langReplies = <int, Completer<void>>{};
    final hwReplies = <int, Completer<void>>{};
    final flushReplies = <int, Completer<void>>{};
    final speakerReplies = StreamController<Map<Object?, Object?>>.broadcast();
    final inOrder = _InOrder(ctrl);
    final speechSeq = _SpeechSeq();
    rx.listen((m) {
      if (m is Map && m.containsKey('voice')) {
        // An utterance's voice, from the speaker isolate.
        inOrder.voice(m['voice'] as int, m['embedding'] as Float32List?, (m['windows'] as List).cast<Float32List>());
      } else if (m is Map && m.containsKey('probe')) {
        // Mid-speech barge-in probe; drop stale results from ended/cancelled speech.
        if ((m['probe'] as int) == speechSeq.active) {
          inOrder.add(SpeechVoice(m['embedding'] as Float32List, m['seconds'] as double));
        }
      } else if (m is Map && m.containsKey('speech')) {
        speechSeq.active = m['speech'] as int;
        inOrder.add(SpeechStarted());
      } else if (m is Map && m.containsKey('speaker')) {
        // [identifySpeakers]: the speaker isolate loaded the model (and its port), or why not.
        speakerReplies.add(m);
      } else if (m is Map && m.containsKey('lang')) {
        // [setLanguage]: the listener isolate updated its active language and recognizer.
        final c = langReplies.remove(m['lang'] as int);
        if (m['error'] != null) {
          c?.completeError(Exception(m['error'] as String));
        } else {
          c?.complete();
        }
      } else if (m is Map && m.containsKey('hw')) {
        // [setHotwords]: the listener isolate reloaded recognizers with the new hotwords.
        final c = hwReplies.remove(m['hw'] as int);
        if (m['error'] != null) {
          c?.completeError(Exception(m['error'] as String));
        } else {
          c?.complete();
        }
      } else if (m is Map && m.containsKey('flush')) {
        // [flush]: completes in order, after any flushed utterance (and its voice) is emitted.
        final c = flushReplies.remove(m['flush'] as int);
        if (c != null) inOrder.done(c);
      } else if (m is Map) {
        // A recording's transcript ([transcribe]).
        final c = transcripts.remove(m['id'] as int);
        if (m['error'] != null) {
          c?.completeError(Exception(m['error'] as String));
        } else {
          c?.complete(m['text'] as String);
        }
      } else if (m is SendPort) {
        ready.complete(m);
      } else if (m is String && m.startsWith('error:')) {
        if (!ready.isCompleted) ready.completeError(m);
      } else if (m == 'dropped') {
        speechSeq.active = -1;
        inOrder.add(SpeechDropped());
      } else if (m is List) {
        speechSeq.active = -1;
        // A transcript; with an id, its voice comes from the speaker isolate.
        inOrder.utterance(m, m.length > 4 ? m[4] as int? : null);
      }
    });
    return Listener._(
      isolate,
      await ready.future,
      rx.sendPort,
      ctrl.stream,
      transcripts,
      langReplies,
      hwReplies,
      flushReplies,
      speakerReplies,
      inOrder,
      speechSeq,
      language,
      hw,
      aliasHw,
    );
  }

  /// Switches the active speech recognition language (and optional specialist [modelDir]) live.
  Future<void> setLanguage(String language, {String? modelDir}) {
    _language = language;
    final id = _nextLang++;
    final c = _langReplies[id] = Completer<void>();
    _send.send(['language', id, language, modelDir]);
    return c.future;
  }

  /// Reloads the transducer recognizers with new [hotwords] and [aliasHotwords] live.
  Future<void> setHotwords(List<String> hotwords, {List<String> aliasHotwords = const []}) {
    _hotwords = List<String>.unmodifiable(hotwords);
    _aliasHotwords = List<String>.unmodifiable(aliasHotwords);
    final id = _nextHw++;
    final c = _hwReplies[id] = Completer<void>();
    _send.send(['hotwords', id, _hotwords, _aliasHotwords]);
    return c.future;
  }

  /// Computes each utterance's speaker embedding with the ONNX [model] from now on (null: stops).
  /// Throws when the model can't be loaded.
  Future<void> identifySpeakers(String? model) async {
    // The listener stops asking for voices before the speaker isolate goes.
    _send.send(['speaker', null]);
    _stopSpeaker();
    if (model == null) return;
    final reply = _speakerReplies.stream.first;
    _speaker = await Isolate.spawn(_speakerMain, [_rx, model]);
    final m = await reply;
    final error = m['speaker'] as String?;
    if (error != null) {
      _stopSpeaker();
      throw Exception(error);
    }
    _send.send(['speaker', m['port']]);
  }

  void _stopSpeaker() {
    _speaker?.kill(priority: Isolate.immediate);
    _speaker = null;
    // What waited for its voice goes on without one.
    _inOrder.giveUp();
  }

  void add(Float32List samples) =>
      _send.send(TransferableTypedData.fromList([samples]));

  /// Drop buffered audio and any half-detected or queued speech (used when switching audio sources or cancelling).
  void reset() {
    _speechSeq.active = -1;
    _inOrder.clear();
    _send.send('reset');
  }

  /// When true, the isolate still runs Silero VAD and emits [SpeechStarted] / [SpeechDropped]
  /// so Minerva knows when somebody is talking in the room, without running STT or speaker
  /// identification (used while the microphone is muted). Leaving VAD-only mode resets the VAD
  /// so speech captured while muted is never transcribed.
  void setVadOnly(bool vadOnly) {
    if (vadOnly) _speechSeq.active = -1;
    _send.send(['vad_only', vadOnly]);
  }

  /// Ends the utterance in progress now (as if silence followed) so it is still transcribed, and
  /// resolves once any flushed events have been queued on [events].
  Future<void> flush() {
    final id = _nextFlush++;
    final c = _flushReplies[id] = Completer<void>();
    _send.send(['flush', id]);
    return c.future;
  }

  /// The transcript of recorded audio ([samples]: 16 kHz mono, any length), empty when there is no
  /// speech in it. Its own VAD cuts it into utterances, as for the mic, so long audio fits the
  /// recognizer; the mic is still heard between them.
  Future<String> transcribe(Float32List samples) {
    final id = _nextTranscript++;
    final c = _transcripts[id] = Completer<String>();
    _send.send(['transcribe', id, TransferableTypedData.fromList([samples])]);
    return c.future;
  }

  void dispose() {
    _isolate.kill(priority: Isolate.immediate);
    _speaker?.kill(priority: Isolate.immediate);
    _inOrder.dispose();
    for (final c in _transcripts.values) {
      c.completeError(StateError('the listener stopped'));
    }
    _transcripts.clear();
    for (final c in _langReplies.values) {
      c.completeError(StateError('the listener stopped'));
    }
    _langReplies.clear();
    for (final c in _hwReplies.values) {
      c.completeError(StateError('the listener stopped'));
    }
    _hwReplies.clear();
    for (final c in _flushReplies.values) {
      if (!c.isCompleted) c.complete();
    }
    _flushReplies.clear();
    unawaited(_speakerReplies.close());
  }

  /// The speaker isolate: the voice of each utterance and of its stretches ([windowStarts]).
  static void _speakerMain(List<Object> args) {
    final out = args[0] as SendPort;
    final so.SpeakerEmbeddingExtractor speaker;
    try {
      so.initBindings();
      speaker = so.SpeakerEmbeddingExtractor(
        config: so.SpeakerEmbeddingExtractorConfig(model: args[1] as String, numThreads: 1, debug: false),
      );
    } catch (e) {
      out.send({'speaker': '$e'});
      return;
    }
    Float32List? voiceOf(Float32List samples, {double minSeconds = voiceMinSeconds}) {
      if (samples.length < minSeconds * 16000) return null;
      final stream = speaker.createStream();
      try {
        stream.acceptWaveform(samples: samples, sampleRate: 16000);
        stream.inputFinished();
        return speaker.isReady(stream) ? speaker.compute(stream) : null;
      } finally {
        stream.free();
      }
    }

    final rx = ReceivePort();
    out.send({'speaker': null, 'port': rx.sendPort});
    rx.listen((m) {
      final msg = m as List;
      if (msg.first == 'probe') {
        final seq = msg[1] as int;
        final seg = (msg[2] as TransferableTypedData).materialize().asFloat32List();
        Float32List? voice;
        try {
          voice = voiceOf(seg, minSeconds: bargeInProbeMinSeconds);
        } catch (_) {
          voice = null;
        }
        if (voice != null) {
          out.send({'probe': seq, 'embedding': voice, 'seconds': seg.length / 16000});
        }
        return;
      }
      final id = msg[0] as int;
      final seg = (msg[1] as TransferableTypedData).materialize().asFloat32List();
      Float32List? voice;
      final windows = <Float32List>[];
      try {
        voice = voiceOf(seg);
        if (voice != null) {
          final w = (windowSeconds * 16000).round();
          final starts = windowStarts(seg.length);
          final refRms = starts.isEmpty ? 0.0 : speechReferenceRms(seg);
          for (final start in starts) {
            final slice = Float32List.sublistView(seg, start, start + w);
            if (!windowHasSpeech(slice, refRms)) continue;
            final v = voiceOf(slice);
            if (v != null) windows.add(v);
          }
        }
      } catch (_) {
        voice = null;
        windows.clear();
      }
      out.send({'voice': id, 'embedding': voice, 'windows': windows});
    });
  }

  static int _hwSeq = 0;

  static so.OfflineRecognizer _openTransducer(
    String dir, {
    List<String> hotwords = defaultHotwords,
    List<String> aliasHotwords = const [],
  }) {
    final tokensPath = '$dir/tokens.txt';
    final lines = File(tokensPath).readAsLinesSync();
    final encoded = encodeWeightedHotwords(lines, primary: hotwords, aliases: aliasHotwords);
    File? hwFile;
    if (encoded.isNotEmpty) {
      hwFile = File(
        '${Directory.systemTemp.path}/minerva_hw_${pid}_${Isolate.current.hashCode}_${_hwSeq++}.txt',
      );
      hwFile.writeAsStringSync('${encoded.join('\n')}\n');
    }
    try {
      return so.OfflineRecognizer(
        so.OfflineRecognizerConfig(
          model: so.OfflineModelConfig(
            transducer: so.OfflineTransducerModelConfig(
              encoder: '$dir/encoder.int8.onnx',
              decoder: '$dir/decoder.int8.onnx',
              joiner: '$dir/joiner.int8.onnx',
            ),
            tokens: tokensPath,
            numThreads: 4,
            modelType: 'nemo_transducer',
            debug: false,
          ),
          decodingMethod: hwFile != null ? 'modified_beam_search' : 'greedy_search',
          maxActivePaths: 4,
          hotwordsFile: hwFile?.path ?? '',
          hotwordsScore: hotwordsScore,
        ),
      );
    } finally {
      if (hwFile != null) {
        try {
          hwFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static void _main(List<Object?> args) {
    final out = args[0] as SendPort;
    final vadModel = args[1] as String;
    final dir = args[2] as String;
    var activeLanguage = args[3] as String;
    final initialLangDir = args[4] as String?;
    var activeHotwords = List<String>.from(args[5] as List);
    var activeAliasHotwords = List<String>.from(args[6] as List);
    try {
      so.initBindings();
      final vadConfig = so.VadModelConfig(
        sileroVad: so.SileroVadModelConfig(
          model: vadModel,
          threshold: vadThreshold,
          minSilenceDuration: endSilence,
          minSpeechDuration: vadMinSpeechSeconds,
          maxSpeechDuration: 30,
        ),
        sampleRate: 16000,
        numThreads: 1,
        debug: false,
      );
      final vad = so.VoiceActivityDetector(
        config: vadConfig,
        bufferSizeInSeconds: 60,
      );
      // The speaker isolate, while speaker identification is on: each utterance long enough to
      // tell goes there (numbered by [nextVoice]) before it is transcribed.
      SendPort? speaker;
      var nextVoice = 0;

      var asr = _openTransducer(dir, hotwords: activeHotwords, aliasHotwords: activeAliasHotwords);
      String? activeLangDir;
      so.OfflineRecognizer? langAsr;

      void loadLanguageModel(String? modelDir, {bool force = false}) {
        if (!force && modelDir == activeLangDir) return;
        langAsr?.free();
        langAsr = null;
        activeLangDir = null;
        if (modelDir != null && File('$modelDir/tokens.txt').existsSync()) {
          langAsr = _openTransducer(
            modelDir,
            hotwords: activeHotwords,
            aliasHotwords: activeAliasHotwords,
          );
          activeLangDir = modelDir;
        }
      }

      loadLanguageModel(initialLangDir);

      String decodeWith(so.OfflineRecognizer rec, Float32List samples) {
        final stream = rec.createStream();
        try {
          stream.acceptWaveform(samples: samples, sampleRate: 16000);
          rec.decode(stream);
          return rec.getResult(stream).text.trim();
        } finally {
          stream.free();
        }
      }

      const win = 512;
      String recognize(Float32List samples, {required double seconds}) {
        final esRec = langAsr;
        if (esRec != null && activeLanguage == 'es') {
          if (seconds <= shortSegmentSeconds) {
            return decodeWith(esRec, samples);
          }
          final text = decodeWith(asr, samples);
          if (looksNonSpanish(text)) {
            final esText = decodeWith(esRec, samples);
            return esText.isNotEmpty ? esText : text;
          }
          return text;
        }
        return decodeWith(asr, samples);
      }

      // Recorded audio, one file at a time; it yields after each utterance so mic chunks queued
      // meanwhile are still taken.
      var files = Future<void>.value();
      Future<void> transcribe(int id, Float32List samples) async {
        final fileVad = so.VoiceActivityDetector(config: vadConfig, bufferSizeInSeconds: 60);
        try {
          final parts = <String>[];
          var found = false;
          Future<void> take() async {
            while (!fileVad.isEmpty()) {
              final seg = fileVad.front().samples;
              fileVad.pop();
              found = true;
              final text = recognize(seg, seconds: seg.length / 16000);
              if (text.isNotEmpty) parts.add(text);
              await Future<void>.delayed(Duration.zero);
            }
          }

          for (var i = 0; i < samples.length; i += win) {
            final end = i + win;
            fileVad.acceptWaveform(end <= samples.length
                ? Float32List.sublistView(samples, i, end)
                : (Float32List(win)..setAll(0, Float32List.sublistView(samples, i))));
            await take();
          }
          fileVad.flush();
          await take();
          // Speech the VAD missed (noise, music under it): a short clip is still worth a try.
          if (!found && samples.length <= 30 * 16000 && samples.isNotEmpty) {
            final text = recognize(samples, seconds: samples.length / 16000);
            if (text.isNotEmpty) parts.add(text);
          }
          out.send({'id': id, 'text': parts.join(' ')});
        } catch (e) {
          out.send({'id': id, 'error': '$e'});
        } finally {
          fileVad.free();
        }
      }

      var buf = Float32List(0);
      var speechRun = 0;
      var speechStartFed = -1;
      var speechSeq = 0;
      var announced = false;
      var vadOnly = false;
      final noiseGate = NoiseFloorGate();
      // The latest audio fed to the VAD, for [preRoll]; [fed] counts the samples since its last
      // reset, as its segments' start does.
      final history = Float32List(32 * 16000);
      var fed = 0;
      void remember(Float32List w) {
        for (var k = 0; k < w.length; k++) {
          history[(fed + k) % history.length] = w[k];
        }
        fed += w.length;
      }

      Float32List withPreRoll(so.SpeechSegment s) {
        final from = max(max(0, s.start - (preRoll * 16000).round()), fed - history.length);
        if (from >= s.start || s.start + s.samples.length > fed) return s.samples;
        final out = Float32List(s.start - from + s.samples.length);
        for (var k = from; k < s.start; k++) {
          out[k - from] = history[k % history.length];
        }
        return out..setAll(s.start - from, s.samples);
      }

      Float32List probeSlice(int startFed) {
        final maxSamples = (bargeInProbeMaxSeconds * 16000).round();
        final earliest = max(0, fed - history.length);
        final availableStart = max(startFed, earliest);
        final length = min(fed - availableStart, maxSamples);
        if (length <= 0) return Float32List(0);
        final from = fed - length;
        final slice = Float32List(length);
        for (var k = 0; k < length; k++) {
          slice[k] = history[(from + k) % history.length];
        }
        return slice;
      }

      void drain({bool flushed = false}) {
        while (!vad.isEmpty()) {
          final closedAt = DateTime.now();
          final front = vad.front();
          final seg = front.samples;
          vad.pop();
          if (vadOnly) {
            if (announced && !vad.isDetected()) {
              announced = false;
              speechStartFed = -1;
              out.send('dropped');
            }
            continue;
          }
          announced = false;
          speechStartFed = -1;
          final s = speaker;
          final id = s != null && seg.length >= voiceMinSeconds * 16000 ? nextVoice++ : null;
          if (id != null) s!.send([id, TransferableTypedData.fromList([seg])]);
          final text = recognize(withPreRoll(front), seconds: seg.length / 16000);
          final speechEnd = flushed
              ? closedAt
              : closedAt.subtract(
                  Duration(milliseconds: (endSilence * 1000).round()),
                );
          final sttDone = DateTime.now();
          out.send([
            text,
            seg.length / 16000,
            speechEnd.microsecondsSinceEpoch,
            sttDone.microsecondsSinceEpoch,
            id,
          ]);
        }
      }

      final rx = ReceivePort();
      out.send(rx.sendPort);
      rx.listen((m) {
        if (m is List && m.first == 'speaker') {
          speaker = m[1] as SendPort?;
          return;
        }
        if (m is List && m.first == 'language') {
          final id = m[1] as int;
          final newLang = m[2] as String;
          final newDir = m[3] as String?;
          try {
            activeLanguage = newLang;
            loadLanguageModel(newDir);
            out.send({'lang': id, 'error': null});
          } catch (e) {
            out.send({'lang': id, 'error': '$e'});
          }
          return;
        }
        if (m is List && m.first == 'hotwords') {
          final id = m[1] as int;
          final newHotwords = List<String>.from(m[2] as List);
          final newAliases = List<String>.from(m[3] as List);
          try {
            if (_sameList(newHotwords, activeHotwords) && _sameList(newAliases, activeAliasHotwords)) {
              out.send({'hw': id, 'error': null});
              return;
            }
            if (!File('$dir/tokens.txt').existsSync()) {
              throw FileSystemException('missing tokens.txt', '$dir/tokens.txt');
            }
            activeHotwords = newHotwords;
            activeAliasHotwords = newAliases;
            asr.free();
            asr = _openTransducer(dir, hotwords: activeHotwords, aliasHotwords: activeAliasHotwords);
            if (activeLangDir != null) loadLanguageModel(activeLangDir, force: true);
            out.send({'hw': id, 'error': null});
          } catch (e) {
            out.send({'hw': id, 'error': '$e'});
          }
          return;
        }
        if (m is List && m.first == 'transcribe') {
          final id = m[1] as int;
          final samples = (m[2] as TransferableTypedData).materialize().asFloat32List();
          files = files
              .then((_) => transcribe(id, samples))
              .catchError((Object e) => out.send({'id': id, 'error': '$e'}));
          return;
        }
        if (m is List && m.first == 'vad_only') {
          final next = m[1] == true;
          if (vadOnly && !next) {
            if (announced) out.send('dropped');
            buf = Float32List(0);
            vad.reset();
            noiseGate.resetGate();
            fed = 0;
            speechRun = 0;
            speechStartFed = -1;
            announced = false;
          }
          vadOnly = next;
          return;
        }
        if (m is List && m.first == 'flush') {
          final id = m[1] as int;
          if (vadOnly) {
            if (announced) out.send('dropped');
            buf = Float32List(0);
            vad.reset();
            noiseGate.resetGate();
            fed = 0;
            speechRun = 0;
            speechStartFed = -1;
            announced = false;
            out.send({'flush': id});
            return;
          }
          if (buf.isNotEmpty) {
            final padded = Float32List(win)..setAll(0, buf);
            remember(padded);
            vad.acceptWaveform(noiseGate.process(padded, speechActive: vad.isDetected()));
            buf = Float32List(0);
          }
          vad.flush();
          drain(flushed: true);
          if (announced) out.send('dropped');
          vad.reset();
          noiseGate.resetGate();
          fed = 0;
          speechRun = 0;
          speechStartFed = -1;
          announced = false;
          out.send({'flush': id});
          return;
        }
        if (m == 'reset') {
          if (announced) out.send('dropped');
          buf = Float32List(0);
          vad.reset();
          noiseGate.resetGate();
          fed = 0;
          speechRun = 0;
          speechStartFed = -1;
          announced = false;
          return;
        }
        final chunk = (m as TransferableTypedData)
            .materialize()
            .asFloat32List();
        final merged = Float32List(buf.length + chunk.length)
          ..setAll(0, buf)
          ..setAll(buf.length, chunk);
        var i = 0;
        while (merged.length - i >= win) {
          final w = Float32List.sublistView(merged, i, i + win);
          if (!vadOnly) remember(w);
          vad.acceptWaveform(noiseGate.process(w, speechActive: vad.isDetected()));
          i += win;
          if (vad.isDetected()) {
            if (speechRun == 0) {
              speechStartFed = max(0, fed - win - (vadMinSpeechSeconds * 16000).round());
            }
            speechRun++;
            if (!announced && speechRun * win / 16000 >= bargeInSeconds) {
              announced = true;
              speechSeq++;
              out.send({'speech': speechSeq});
            }
            final s = speaker;
            if (announced && !vadOnly && s != null && speechStartFed >= 0 && shouldProbeAtFrame(speechRun)) {
              final slice = probeSlice(speechStartFed);
              if (slice.length >= (bargeInProbeMinSeconds * 16000).round()) {
                s.send(['probe', speechSeq, TransferableTypedData.fromList([slice])]);
              }
            }
          } else {
            speechRun = 0;
            speechStartFed = -1;
            if (vadOnly && announced) {
              announced = false;
              out.send('dropped');
            }
          }
          drain();
        }
        buf = Float32List.fromList(Float32List.sublistView(merged, i));
      });
    } catch (e) {
      out.send('error: $e');
    }
  }
}

/// Hands the events on in the order they happened, each utterance once its voice came from the
/// speaker isolate (usually before its transcript: it is quicker), or without one after
/// [voiceTimeout].
class _InOrder {
  _InOrder(this._out);

  static const voiceTimeout = Duration(seconds: 3);

  final StreamController<HeardEvent> _out;

  /// [HeardEvent]s and [_Waiting] utterances.
  final _queue = <Object>[];

  /// Voices that came before their transcript.
  final _early = <int, (Float32List?, List<Float32List>)>{};
  Timer? _timer;

  void add(HeardEvent e) {
    _queue.add(e);
    _emit();
  }

  /// Completes [c] once every preceding event (including waiting utterances) has been emitted.
  void done(Completer<void> c) {
    _queue.add(c);
    _emit();
  }

  /// A transcript from the listener isolate ([m]: text, seconds, speech end, STT done); [id]: the
  /// number its voice comes with, null when it has none.
  void utterance(List<Object?> m, int? id) {
    final w = _Waiting(m);
    if (id == null) {
      w.done = true;
    } else {
      w.id = id;
      final v = _early.remove(id);
      if (v != null) {
        w
          ..voice = v.$1
          ..windows = v.$2
          ..done = true;
      }
    }
    _queue.add(w);
    _emit();
  }

  void voice(int id, Float32List? voice, List<Float32List> windows) {
    for (final q in _queue) {
      if (q is _Waiting && q.id == id) {
        q
          ..voice = voice
          ..windows = windows
          ..done = true;
        return _emit();
      }
    }
    _early[id] = (voice, windows);
  }

  /// No voice is coming (the speaker isolate stopped, or is too slow): what waits goes on without.
  void giveUp() {
    for (final q in _queue) {
      if (q is _Waiting) q.done = true;
    }
    _early.clear();
    _emit();
  }

  /// Drops any pending events/utterances queued behind the speaker isolate while resolving
  /// pending flush barriers so callers never stall.
  void clear() {
    _timer?.cancel();
    _timer = null;
    _early.clear();
    for (final q in _queue) {
      if (q is Completer<void> && !q.isCompleted) q.complete();
    }
    _queue.clear();
  }

  void dispose() {
    clear();
  }

  void _emit() {
    while (_queue.isNotEmpty) {
      final q = _queue.first;
      if (q is _Waiting) {
        if (!q.done) break;
        _out.add(q.utterance);
        _queue.removeAt(0);
      } else if (q is Completer<void>) {
        _queue.removeAt(0);
        if (!q.isCompleted) q.complete();
        // Yield one microtask so flush() continuations run before any post-flush events.
        if (_queue.isNotEmpty) scheduleMicrotask(_emit);
        break;
      } else {
        _out.add(q as HeardEvent);
        _queue.removeAt(0);
      }
    }
    _timer?.cancel();
    _timer = _queue.isEmpty ? null : Timer(voiceTimeout, giveUp);
  }
}

class _SpeechSeq {
  int active = -1;
}

class _Waiting {
  _Waiting(this.m);

  final List<Object?> m;
  int? id;
  Float32List? voice;
  List<Float32List> windows = const [];
  bool done = false;

  Utterance get utterance => Utterance(
        m[0] as String,
        m[1] as double,
        DateTime.fromMicrosecondsSinceEpoch(m[2] as int),
        DateTime.fromMicrosecondsSinceEpoch(m[3] as int),
        voice: voice,
        windows: windows,
      );
}
