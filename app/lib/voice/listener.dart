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
  Utterance(this.text, this.seconds, this.speechEnd, this.sttDone, {this.voice});

  final String text;
  final double seconds;

  /// The speaker embedding of its audio, while speaker identification is on
  /// ([Listener.identifySpeakers]) and it is long enough to tell.
  final Float32List? voice;

  /// Estimated real end of speech (VAD close minus the end silence) and when STT finished.
  final DateTime speechEnd;
  final DateTime sttDone;
}

/// Voice activity detection + speech recognition (Silero VAD + Parakeet v3) in a background isolate.
///
/// Feed it echo-cancelled 16 kHz mic audio with [add]; it emits [SpeechStarted], then [Utterance]
/// or [SpeechDropped]. The same recognizer also transcribes recorded audio ([transcribe]).
/// With a speaker-embedding model ([identifySpeakers]) each utterance carries its voice too.
class Listener {
  Listener._(this._isolate, this._send, this.events, this._transcripts, this._speakerReplies);

  static const double endSilence = 0.4;
  static const double bargeInSeconds = 0.3;

  /// Audio put back before each segment: the VAD starts it late and cuts soft onsets (the "m" of
  /// "Minerva", so Parakeet wrote "Merva", "Nerva" or nothing). 0.3 s fixed most of them in a test
  /// with Spanish voices.
  static const double preRoll = 0.3;

  final Isolate _isolate;
  final SendPort _send;
  final Stream<HeardEvent> events;
  final Map<int, Completer<String>> _transcripts;
  int _nextTranscript = 0;
  final StreamController<String?> _speakerReplies;

  /// Utterances shorter than this carry no voice (see [Utterance.voice]).
  static const double voiceMinSeconds = 1.0;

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
    final speakerReplies = StreamController<String?>.broadcast();
    rx.listen((m) {
      if (m is Map && m.containsKey('speaker')) {
        // [identifySpeakers]: null when the model loaded, else why not.
        speakerReplies.add(m['speaker'] as String?);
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
        ctrl.add(SpeechStarted());
      } else if (m == 'dropped') {
        ctrl.add(SpeechDropped());
      } else if (m is List) {
        ctrl.add(
          Utterance(
            m[0] as String,
            m[1] as double,
            DateTime.fromMicrosecondsSinceEpoch(m[2] as int),
            DateTime.fromMicrosecondsSinceEpoch(m[3] as int),
            voice: m.length > 4 ? m[4] as Float32List? : null,
          ),
        );
      }
    });
    return Listener._(isolate, await ready.future, ctrl.stream, transcripts, speakerReplies);
  }

  /// Computes each utterance's speaker embedding with the ONNX [model] from now on (null: stops).
  /// Throws when the model can't be loaded.
  Future<void> identifySpeakers(String? model) async {
    final reply = _speakerReplies.stream.first;
    _send.send(['speaker', model]);
    final error = await reply;
    if (error != null) throw Exception(error);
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
    for (final c in _transcripts.values) {
      c.completeError(StateError('the listener stopped'));
    }
    _transcripts.clear();
    unawaited(_speakerReplies.close());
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
      so.SpeakerEmbeddingExtractor? speaker;
      Float32List? voiceOf(Float32List samples) {
        final s = speaker;
        if (s == null || samples.length < voiceMinSeconds * 16000) return null;
        final stream = s.createStream();
        try {
          stream.acceptWaveform(samples: samples, sampleRate: 16000);
          stream.inputFinished();
          return s.isReady(stream) ? s.compute(stream) : null;
        } finally {
          stream.free();
        }
      }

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
          final text = recognize(withPreRoll(front));
          final speechEnd = closedAt.subtract(
            Duration(milliseconds: (endSilence * 1000).round()),
          );
          final sttDone = DateTime.now();
          Float32List? voice;
          try {
            voice = voiceOf(seg);
          } catch (_) {
            voice = null;
          }
          out.send([
            text,
            seg.length / 16000,
            speechEnd.microsecondsSinceEpoch,
            sttDone.microsecondsSinceEpoch,
            voice,
          ]);
        }
      }

      final rx = ReceivePort();
      out.send(rx.sendPort);
      rx.listen((m) {
        if (m is List && m.first == 'speaker') {
          speaker?.free();
          speaker = null;
          final model = m[1] as String?;
          try {
            if (model != null) {
              speaker = so.SpeakerEmbeddingExtractor(
                config: so.SpeakerEmbeddingExtractorConfig(model: model, numThreads: 1, debug: false),
              );
            }
            out.send({'speaker': null});
          } catch (e) {
            out.send({'speaker': '$e'});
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
