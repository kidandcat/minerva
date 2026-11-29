import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/voice_levels.dart';
import 'package:minerva/voice/voice_profile.dart';
import 'package:minerva/voice/voice_speakers.dart';
import 'package:minerva/voice/voice_tools.dart';

Float32List vec(int axis) => Float32List(192)..[axis] = 1;

void main() {
  late Map<String, String> kv;
  late VoiceLevels levels;
  setUp(() {
    kv = {};
    levels = VoiceLevels(get: (k) => kv[k], set: (k, v) => v == null ? kv.remove(k) : kv[k] = v);
  });

  group('VoiceLevels', () {
    test('out of the box: 0 nothing, 1 no tools (talk and the web), 2 the display and reminders, 3 everything', () {
      for (final t in ['show', 'run_command', 'create_routine', 'memory_save', 'voice_level']) {
        expect(levels.allows(0, t), isFalse, reason: t);
        expect(levels.allows(1, t), isFalse, reason: t);
        expect(levels.allows(3, t), isTrue, reason: t);
      }
      expect(levels.allows(2, 'show'), isTrue);
      expect(levels.allows(2, 'video'), isTrue);
      expect(levels.allows(2, 'create_routine'), isTrue);
      for (final t in ['run_command', 'computer', 'vault_list', 'start_worker', 'telegram_send', 'memory_save', 'update_routine']) {
        expect(levels.allows(2, t), isFalse, reason: t);
      }
      expect(levels.tools(3), isNull);
    });

    test('the owner changes levels 1 and 2; levels add up; voice_* tools stay level 3', () {
      levels.setOwn(1, {'show'});
      expect(levels.allows(1, 'show'), isTrue);
      expect(levels.allows(2, 'show'), isTrue, reason: 'level 2 has level 1\'s tools');
      levels.setOwn(2, {'voice_level', 'clear'});
      expect(levels.allows(2, 'voice_level'), isFalse);
      expect(levels.allows(2, 'clear'), isTrue);
      expect(levels.allows(2, 'video'), isFalse, reason: 'its list was replaced');
      levels.setOwn(2, null);
      expect(levels.allows(2, 'video'), isTrue);
      kv[VoiceLevels.key] = 'not json';
      expect(levels.own(2), VoiceLevels.defaults[2]);
    });

    test('the brain is told the levels and the tags', () {
      final p = levels.promptSection();
      expect(p, contains('[speaker: Olga, level 1, 0.78]'));
      expect(p, contains('fingerprint'));
      expect(p, contains('voice_level'));
      expect(p, contains('create_routine'));
    });
  });

  group('VoiceTools', () {
    late Directory tmp;
    late VoiceSpeakers speakers;
    late VoiceTools tools;
    final now = DateTime(2026, 11, 29, 12);
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-voice-tools-test');
      speakers = VoiceSpeakers('${tmp.path}/voice_speakers.json', model: 'm');
      tools = VoiceTools(
        speakers: speakers,
        levels: levels,
        owner: VoiceProfile('${tmp.path}/voice_profile.json', model: 'm'),
        knownTools: () => {'show', 'clear', 'run_command', 'voice_list', 'create_routine'},
        clock: () => now,
      );
    });
    tearDown(() async {
      await speakers.saved;
      tmp.deleteSync(recursive: true);
    });

    test('"esa voz es Olga, nivel 2": names and levels the voice heard last', () async {
      speakers.learn(vec(1), now.subtract(const Duration(minutes: 30)));
      speakers.learn(vec(2), now.subtract(const Duration(minutes: 1)));
      var list = (await tools.call('voice_list', {})).text;
      expect(list, isNot(contains('No other voices yet.')));
      expect(list, contains('- 2: (unnamed), level 0, 1 sample, last heard'));
      expect(list, contains('(1 min ago)'));
      expect(list.indexOf('- 2:'), lessThan(list.indexOf('- 1:')), reason: 'newest first');

      expect((await tools.call('voice_name', {'voice': 'last', 'name': 'Olga'})).text, 'ok: voice 2 is now Olga (level 0)');
      expect((await tools.call('voice_level', {'voice': 'Olga', 'level': 2})).text, 'ok: Olga is level 2');
      expect(speakers.find('2')!.level, 2);
      expect((await tools.call('voice_level', {'voice': 'olga', 'level': 5})).isError, isTrue);
      expect((await tools.call('voice_name', {'voice': '1', 'name': 'olga'})).isError, isTrue);
      expect((await tools.call('voice_level', {'voice': 'nadie', 'level': 1})).text, contains('no voice profile "nadie"'));

      expect((await tools.call('voice_merge', {'voice': '1', 'into': 'Olga'})).text,
          'ok: voice 1 merged into Olga (level 2, 2 samples)');
      list = (await tools.call('voice_list', {})).text;
      expect(list, isNot(contains('- 1:')));
      expect((await tools.call('voice_delete', {'voice': 'Olga'})).text, 'ok: deleted Olga');
      expect((await tools.call('voice_list', {})).text, contains('No other voices yet.'));
    });

    test('voice_level_tools changes levels 1 and 2, only with real tools, never voice_*', () async {
      expect((await tools.call('voice_level_tools', {'level': 1, 'add': ['show']})).text, 'ok: level 1 may use show');
      expect(levels.allows(1, 'show'), isTrue);
      expect((await tools.call('voice_level_tools', {'level': 2, 'remove': ['create_routine']})).text,
          isNot(contains('create_routine')));
      expect(levels.allows(2, 'create_routine'), isFalse);
      expect((await tools.call('voice_level_tools', {'level': 2, 'add': ['nope']})).text, 'error: no such tool: nope');
      expect((await tools.call('voice_level_tools', {'level': 2, 'add': ['voice_list']})).isError, isTrue);
      expect((await tools.call('voice_level_tools', {'level': 3, 'add': ['show']})).isError, isTrue);
      await tools.call('voice_level_tools', {'level': 2, 'reset': true});
      expect(levels.allows(2, 'create_routine'), isTrue);
      expect((await tools.call('voice_level_tools', {'level': 1, 'tools': <String>[]})).text,
          'ok: level 1 may use none of Minerva\'s tools');
      expect((await tools.call('voice_list', {})).text, contains('Level 1 (conversation and web search) may use: none'));
    });
  });
}
