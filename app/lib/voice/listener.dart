import 'dart:async';
import 'dart:isolate';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

/// Something the listener heard.
sealed class HeardEvent {}

/// The user has been talking continuously for [bargeInSeconds]: enough to interrupt the assistant.
class SpeechStarted extends HeardEvent {}

/// Speech announced with [SpeechStarted] was thrown away ([Listener.reset]): no [Utterance] follows.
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

/// Voice activity detection + speech recognition (Silero VAD + Parakeet v3) in a background isolate.
///
/// Feed it echo-cancelled 16 kHz mic audio with [add]; it emits [SpeechStarted], then [Utterance]
/// or [SpeechDropped]. The same recognizer also transcribes recorded audio ([transcribe]).
/// With a speaker-embedding model ([identifySpeakers]) each utterance carries its voice too,
/// computed in an isolate of its own while the utterance is transcribed, so it adds no latency.
class Listener {
  Listener._(this._isolate, this._send, this._rx, this.events, this._transcripts, this._speakerReplies, this._inOrder);

  static const double endSilence = 0.4;
  static const double bargeInSeconds = 0.3;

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

  /// Computes the voices while speaker identification is on.
  Isolate? _speaker;
  final Map<int, Completer<String>> _transcripts;
  int _nextTranscript = 0;
  final StreamController<Map<Object?, Object?>> _speakerReplies;

  /// Utterances shorter than this carry no voice (see [Utterance.voice]).
  static const double voiceMinSeconds = 1.0;

  /// The stretches of an utterance judged one by one ([Utterance.windows]): this long, half of
  /// one apart, at most [maxWindows] (spread further apart in a long utterance).
  static const double windowSeconds = 1.5;
  static const int maxWindows = 10;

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

  static Future<Listener> start({
    required String vadModel,
    required String parakeetDir,
  }) async {
    final rx = ReceivePort();
    final isolate = await Isolate.spawn(_main, [
      rx.sendPort,
      vadModel,
      parakeetDir,
    ]);
    final ready = Completer<SendPort>();
    final ctrl = StreamController<HeardEvent>.broadcast();
    final transcripts = <int, Completer<String>>{};
    final speakerReplies = StreamController<Map<Object?, Object?>>.broadcast();
    final inOrder = _InOrder(ctrl);
    rx.listen((m) {
      if (m is Map && m.containsKey('voice')) {
        // An utterance's voice, from the speaker isolate.
        inOrder.voice(m['voice'] as int, m['embedding'] as Float32List?, (m['windows'] as List).cast<Float32List>());
      } else if (m is Map && m.containsKey('speaker')) {
        // [identifySpeakers]: the speaker isolate loaded the model (and its port), or why not.
        speakerReplies.add(m);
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
      } else if (m == 'speech') {
        inOrder.add(SpeechStarted());
      } else if (m == 'dropped') {
        inOrder.add(SpeechDropped());
      } else if (m is List) {
        // A transcript; with an id, its voice comes from the speaker isolate.
        inOrder.utterance(m, m.length > 4 ? m[4] as int? : null);
      }
    });
    return Listener._(isolate, await ready.future, rx.sendPort, ctrl.stream, transcripts, speakerReplies, inOrder);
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

  /// Drop buffered audio and any half-detected speech (used when the mic is muted).
  void reset() => _send.send('reset');

  /// Ends the utterance in progress now (as if silence followed) so it is still transcribed.
  void flush() => _send.send('flush');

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
    Float32List? voiceOf(Float32List samples) {
      if (samples.length < voiceMinSeconds * 16000) return null;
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
      final id = (m as List)[0] as int;
      final seg = (m[1] as TransferableTypedData).materialize().asFloat32List();
      Float32List? voice;
      final windows = <Float32List>[];
      try {
        voice = voiceOf(seg);
        if (voice != null) {
          final w = (windowSeconds * 16000).round();
          for (final start in windowStarts(seg.length)) {
            final v = voiceOf(Float32List.sublistView(seg, start, start + w));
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

  static void _main(List<Object> args) {
    final out = args[0] as SendPort;
    final vadModel = args[1] as String;
    final dir = args[2] as String;
    try {
      so.initBindings();
      final vadConfig = so.VadModelConfig(
        sileroVad: so.SileroVadModelConfig(
          model: vadModel,
          threshold: 0.5,
          minSilenceDuration: endSilence,
          minSpeechDuration: 0.25,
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

      final asr = so.OfflineRecognizer(
        so.OfflineRecognizerConfig(
          model: so.OfflineModelConfig(
            transducer: so.OfflineTransducerModelConfig(
              encoder: '$dir/encoder.int8.onnx',
              decoder: '$dir/decoder.int8.onnx',
              joiner: '$dir/joiner.int8.onnx',
            ),
            tokens: '$dir/tokens.txt',
            numThreads: 4,
            modelType: 'nemo_transducer',
            debug: false,
          ),
        ),
      );
      const win = 512;
      String recognize(Float32List samples) {
        final stream = asr.createStream();
        stream.acceptWaveform(samples: samples, sampleRate: 16000);
        asr.decode(stream);
        final text = asr.getResult(stream).text.trim();
        stream.free();
        return text;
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
              final text = recognize(seg);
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
            final text = recognize(samples);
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
      var announced = false;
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

      void drain() {
        while (!vad.isEmpty()) {
          final closedAt = DateTime.now();
          final front = vad.front();
          final seg = front.samples;
          vad.pop();
          announced = false;
          final s = speaker;
          final id = s != null && seg.length >= voiceMinSeconds * 16000 ? nextVoice++ : null;
          if (id != null) s!.send([id, TransferableTypedData.fromList([seg])]);
          final text = recognize(withPreRoll(front));
          final speechEnd = closedAt.subtract(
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
        if (m is List && m.first == 'transcribe') {
          final id = m[1] as int;
          final samples = (m[2] as TransferableTypedData).materialize().asFloat32List();
          files = files
              .then((_) => transcribe(id, samples))
              .catchError((Object e) => out.send({'id': id, 'error': '$e'}));
          return;
        }
        if (m == 'flush') {
          vad.flush();
          drain();
          buf = Float32List(0);
          vad.reset();
          fed = 0;
          speechRun = 0;
          announced = false;
          return;
        }
        if (m == 'reset') {
          if (announced) out.send('dropped');
          buf = Float32List(0);
          vad.reset();
          fed = 0;
          speechRun = 0;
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
          remember(w);
          vad.acceptWaveform(w);
          i += win;
          if (vad.isDetected()) {
            speechRun++;
            if (!announced && speechRun * win / 16000 >= bargeInSeconds) {
              announced = true;
              out.send('speech');
            }
          } else {
            speechRun = 0;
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

  void dispose() => _timer?.cancel();

  void _emit() {
    while (_queue.isNotEmpty) {
      final q = _queue.first;
      if (q is _Waiting) {
        if (!q.done) break;
        _out.add(q.utterance);
      } else {
        _out.add(q as HeardEvent);
      }
      _queue.removeAt(0);
    }
    _timer?.cancel();
    _timer = _queue.isEmpty ? null : Timer(voiceTimeout, giveUp);
  }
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
