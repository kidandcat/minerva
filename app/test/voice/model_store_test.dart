import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/model_store.dart';

void main() {
  test('every model download is pinned to a SHA-256', () {
    for (final m in [...models, ...languageSttModels.values, speakerModel]) {
      expect(m.sha256, matches(RegExp(r'^[0-9a-f]{64}$')), reason: m.url);
    }
  });

  test('sha256Of hashes a file', () async {
    final tmp = Directory.systemTemp.createTempSync('minerva-models-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final f = File('${tmp.path}/a')..writeAsStringSync('abc');
    expect(await ModelStore.sha256Of(f.path), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  });

  test('language STT helpers report availability and installed paths', () async {
    final tmp = Directory.systemTemp.createTempSync('minerva-lang-stt-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final store = ModelStore()..dir = tmp.path;

    expect(store.hasLanguageStt('es'), isTrue);
    expect(store.hasLanguageStt('en'), isFalse);
    expect(store.sttDirIfInstalled('es'), isNull);
    expect(store.sttDirIfInstalled('en'), isNull);
    expect(await store.sttForLanguage('en'), isNull);

    final esDir = Directory('${tmp.path}/$fastConformerEsDir')..createSync(recursive: true);
    File('${esDir.path}/tokens.txt').writeAsStringSync('<unk> 0\n');
    expect(store.sttDirIfInstalled('es'), esDir.path);
    expect(await store.sttForLanguage('es'), esDir.path);
  });
}
