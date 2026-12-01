import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../app/dev_env.dart';
import '../l10n/l10n.dart';

/// One downloadable model: a single file or a .tar.bz2 that unpacks into [dirName].
class ModelSpec {
  const ModelSpec(
      {required this.label, required this.url, required this.checkPath, required this.sha256, this.archive = false});

  /// The download's SHA-256 (hex), checked before it is used or unpacked: native code parses
  /// these files, so a release asset swapped upstream must not reach it. From GitHub's asset
  /// digest (or the file itself, for assets older than digests).
  final String sha256;

  /// Its name for the user, in the UI language.
  final String Function(AppLocalizations l) label;
  final String url;

  /// Path relative to the models dir that exists once the model is installed.
  final String checkPath;
  final bool archive;
}

const _base = 'https://github.com/k2-fsa/sherpa-onnx/releases/download';
const vadFile = 'silero_vad_v5.onnx';
const parakeetDir = 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8';
const fastConformerEsDir = 'sherpa-onnx-nemo-fast-conformer-transducer-es-1424-int8';
const supertonicDir = 'sherpa-onnx-supertonic-3-tts-int8-2026-05-11';
const speakerFile = '3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx';

String _vadLabel(AppLocalizations l) => l.modelVad;
String _sttLabel(AppLocalizations l) => l.modelStt;
String _sttEsLabel(AppLocalizations l) => l.modelSttEs;
String _voiceLabel(AppLocalizations l) => l.modelVoice;

const models = [
  ModelSpec(
      label: _vadLabel,
      url: '$_base/asr-models/$vadFile',
      checkPath: vadFile,
      sha256: '6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396'),
  ModelSpec(
      label: _sttLabel,
      url: '$_base/asr-models/$parakeetDir.tar.bz2',
      checkPath: '$parakeetDir/tokens.txt',
      sha256: '1495e91b59d7fc53ddca91f3431758ec99f8fa253fdb0e1e851be0f72b14b0f9',
      archive: true),
  ModelSpec(
      label: _voiceLabel,
      url: '$_base/tts-models/$supertonicDir.tar.bz2',
      checkPath: '$supertonicDir/voice.bin',
      sha256: '82fa96f91c4ef8abaae3a14a3f4153facf88bed821d1f7331cec2700f432c427',
      archive: true),
];

/// Spanish specialist STT model used for short Spanish utterances and cross-language fallback.
const fastConformerEsModel = ModelSpec(
    label: _sttEsLabel,
    url: '$_base/asr-models/$fastConformerEsDir.tar.bz2',
    checkPath: '$fastConformerEsDir/tokens.txt',
    sha256: 'd6d29ffd560c366da1b177b71e79d8733a9a9910dd1ace282d9bfae94e056210',
    archive: true);

/// Language-specific STT models keyed by ISO 639-1 language code.
const languageSttModels = <String, ModelSpec>{
  'es': fastConformerEsModel,
};

String _speakerLabel(AppLocalizations l) => l.modelSpeaker;

/// Tells the owner's voice from others' (automatic wake word mode); downloaded when that mode is
/// first used, not on the first run.
const speakerModel = ModelSpec(
    label: _speakerLabel,
    url: '$_base/speaker-recongition-models/$speakerFile',
    checkPath: speakerFile,
    sha256: '98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5');

/// Finds or downloads the local voice models (first run).
///
/// Location: `~/Library/Application Support/<bundle id>/models`, or `MINERVA_MODELS_DIR` if set.
class ModelStore extends ChangeNotifier {
  late String dir;
  bool ready = false;
  String status = '';

  /// The current model is unpacking (no progress to show).
  bool installing = false;
  double progress = 0; // 0..1 of the current download
  String? error;

  String get vad => '$dir/$vadFile';
  String get parakeet => '$dir/$parakeetDir';
  String get supertonic => '$dir/$supertonicDir';

  final Map<String, Future<String>> _langStt = {};

  bool hasLanguageStt(String lang) => languageSttModels.containsKey(lang);

  String _dirForSpec(ModelSpec spec) => '$dir/${spec.checkPath.split('/').first}';

  /// Directory of the language-specific STT model for [lang] if already installed locally, else null.
  String? sttDirIfInstalled(String lang) {
    final spec = languageSttModels[lang];
    if (spec == null) return null;
    return File('$dir/${spec.checkPath}').existsSync() ? _dirForSpec(spec) : null;
  }

  /// Directory of the language-specific STT model for [lang], downloading it first if needed,
  /// or null when [lang] has no dedicated STT model.
  Future<String?> sttForLanguage(String lang) {
    final spec = languageSttModels[lang];
    if (spec == null) return Future.value(null);
    return _langStt[lang] ??= () async {
      final path = '$dir/${spec.checkPath}';
      try {
        if (!File(path).existsSync()) {
          await _download(spec);
          status = '';
        }
        return _dirForSpec(spec);
      } catch (e) {
        _langStt.remove(lang);
        rethrow;
      }
    }();
  }

  /// The speaker-embedding model's path, downloaded first if needed (once at a time).
  Future<String> speaker() => _speaker ??= () async {
        final path = '$dir/${speakerModel.checkPath}';
        try {
          if (!File(path).existsSync()) {
            await _download(speakerModel);
            status = '';
          }
          return path;
        } catch (e) {
          _speaker = null;
          rethrow;
        }
      }();
  Future<String>? _speaker;

  Future<void> ensure() async {
    final override = DevEnv.get('MINERVA_MODELS_DIR');
    dir = override ?? '${(await getApplicationSupportDirectory()).path}/models';
    await Directory(dir).create(recursive: true);
    try {
      for (final m in models) {
        if (File('$dir/${m.checkPath}').existsSync()) continue;
        await _download(m);
      }
      ready = true;
      status = '';
      installing = false;
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  /// The SHA-256 (hex) of the file at [path], by the system's shasum (fast, off the UI isolate).
  static Future<String> sha256Of(String path) async {
    final r = await Process.run('/usr/bin/shasum', ['-a', '256', path]);
    if (r.exitCode != 0) throw ProcessException('shasum', [path], '${r.stderr}', r.exitCode);
    return '${r.stdout}'.split(' ').first.trim().toLowerCase();
  }

  Future<void> _download(ModelSpec m) async {
    status = strings.modelDownloading(m.label(strings));
    installing = false;
    progress = 0;
    notifyListeners();
    final name = m.url.split('/').last;
    final tmp = File('$dir/$name.part');
    final client = http.Client();
    try {
      final res = await client.send(http.Request('GET', Uri.parse(m.url)));
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode} for ${m.url}');
      final total = res.contentLength ?? 0;
      var got = 0;
      var lastNotify = DateTime.now();
      final sink = tmp.openWrite();
      await for (final chunk in res.stream) {
        sink.add(chunk);
        got += chunk.length;
        if (total > 0 && DateTime.now().difference(lastNotify).inMilliseconds > 100) {
          progress = got / total;
          lastNotify = DateTime.now();
          notifyListeners();
        }
      }
      await sink.close();
    } finally {
      client.close();
    }
    final sum = await sha256Of(tmp.path);
    if (sum != m.sha256) {
      await tmp.delete();
      throw StateError('${m.url} is not the expected file (SHA-256 $sum, expected ${m.sha256}): not installed');
    }
    if (m.archive) {
      status = strings.modelInstalling(m.label(strings));
      installing = true;
      notifyListeners();
      // macOS always ships bsdtar, which handles .tar.bz2 natively and streams to disk.
      final r = await Process.run('/usr/bin/tar', ['xjf', tmp.path, '-C', dir]);
      await tmp.delete();
      if (r.exitCode != 0) throw ProcessException('tar', ['xjf', name], '${r.stderr}', r.exitCode);
    } else {
      await tmp.rename('$dir/$name');
    }
  }
}
