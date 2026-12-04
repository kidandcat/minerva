import 'dart:convert';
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
      for (final t in ['show', 'run_command', 'routine', 'memory_save', 'voice']) {
        expect(levels.allows(0, t), isFalse, reason: t);
        expect(levels.allows(1, t), isFalse, reason: t);
        expect(levels.allows(3, t), isTrue, reason: t);
      }
      expect(levels.allows(2, 'show'), isTrue);
      expect(levels.allows(2, 'video'), isTrue);
      expect(levels.allows(2, 'routine'), isTrue);
      for (final t in ['run_command', 'computer', 'vault_list', 'start_worker', 'telegram_send', 'memory_save', 'webhook']) {
        expect(levels.allows(2, t), isFalse, reason: t);
      }
      expect(levels.tools(3), isNull);
    });

    test('the owner changes levels 1 and 2; levels add up; the voice tool stays level 3', () {
      levels.setOwn(1, {'show'});
      expect(levels.allows(1, 'show'), isTrue);
      expect(levels.allows(2, 'show'), isTrue, reason: 'level 2 has level 1\'s tools');
      levels.setOwn(2, {'voice', 'voice_level', 'clear'});
      expect(levels.allows(2, 'voice'), isFalse);
      expect(levels.allows(2, 'voice_level'), isFalse);
      expect(levels.allows(2, 'clear'), isTrue);
      expect(levels.allows(2, 'video'), isFalse, reason: 'its list was replaced');
      levels.setOwn(2, null);
      expect(levels.allows(2, 'video'), isTrue);
      kv[VoiceLevels.key] = jsonEncode({'2': ['create_routine', 'log_routine_run', 'webhook_list', 'show']});
      expect(levels.own(2), {'routine', 'webhook_list', 'show'}, reason: 'lists saved before the tools were merged');
      kv[VoiceLevels.key] = 'not json';
      expect(levels.own(2), VoiceLevels.defaults[2]);
    });

    test('the brain is told the levels and the tags', () {
      final p = levels.promptSection();
      expect(p, contains('[speaker: Ana, level 1, 0.78]'));
      expect(p, contains('fingerprint'));
      expect(p, contains('level_tools'));
      expect(p, contains('routine'));
    });
  });

  group('VoiceTools', () {
    late Directory tmp;
    late VoiceProfile owner;
    late VoiceSpeakers speakers;
    late VoiceTools tools;
    final now = DateTime(2026, 11, 29, 12);
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-voice-tools-test');
      owner = VoiceProfile('${tmp.path}/voice_profile.json', model: 'm');
      speakers = VoiceSpeakers('${tmp.path}/voice_speakers.json', model: 'm');
      tools = VoiceTools(
        speakers: speakers,
        levels: levels,
        owner: owner,
        knownTools: () => {'show', 'clear', 'run_command', 'voice', 'routine'},
        clock: () => now,
      );
    });
    tearDown(() async {
      await owner.saved;
      await speakers.saved;
      tmp.deleteSync(recursive: true);
    });

    test('"that voice is Ana, level 2": names and levels the voice heard last', () async {
      speakers.learn(vec(1), now.subtract(const Duration(minutes: 30)));
      speakers.learn(vec(2), now.subtract(const Duration(minutes: 1)));
      var list = (await tools.call('voice', {'action': 'list'})).text;
      expect(list, isNot(contains('No other voices yet.')));
      expect(list, contains('- 2: (unnamed), level 0, 1 sample, last heard'));
      expect(list, contains('(1 min ago)'));
      expect(list.indexOf('- 2:'), lessThan(list.indexOf('- 1:')), reason: 'newest first');

      expect((await tools.call('voice', {'action': 'name', 'voice': 'last', 'name': 'Ana'})).text, 'ok: voice 2 is now Ana (level 0)');
      expect((await tools.call('voice', {'action': 'level', 'voice': 'Ana', 'level': 2})).text, 'ok: Ana is level 2');
      expect(speakers.find('2')!.level, 2);
      expect((await tools.call('voice', {'action': 'level', 'voice': 'ana', 'level': 5})).isError, isTrue);
      expect((await tools.call('voice', {'action': 'name', 'voice': '1', 'name': 'ana'})).isError, isTrue);
      expect((await tools.call('voice', {'action': 'level', 'voice': 'nadie', 'level': 1})).text, contains('no voice profile "nadie"'));

      expect((await tools.call('voice', {'action': 'merge', 'voice': '1', 'into': 'Ana'})).text,
          'ok: voice 1 merged into Ana (level 2, 2 samples)');
      list = (await tools.call('voice', {'action': 'list'})).text;
      expect(list, isNot(contains('- 1:')));
      expect((await tools.call('voice', {'action': 'delete', 'voice': 'Ana'})).text, 'ok: deleted Ana');
      expect((await tools.call('voice', {'action': 'list'})).text, contains('No other voices yet.'));
    });

    test('level_tools changes levels 1 and 2, only with real tools, never voice', () async {
      expect((await tools.call('voice', {'action': 'level_tools', 'level': 1, 'add': ['show']})).text, 'ok: level 1 may use show');
      expect(levels.allows(1, 'show'), isTrue);
      expect((await tools.call('voice', {'action': 'level_tools', 'level': 2, 'remove': ['routine']})).text,
          isNot(contains('routine')));
      expect(levels.allows(2, 'routine'), isFalse);
      expect((await tools.call('voice', {'action': 'level_tools', 'level': 2, 'add': ['nope']})).text, 'error: no such tool: nope');
      expect((await tools.call('voice', {'action': 'level_tools', 'level': 2, 'add': ['voice']})).isError, isTrue);
      expect((await tools.call('voice', {'action': 'level_tools', 'level': 3, 'add': ['show']})).isError, isTrue);
      await tools.call('voice', {'action': 'level_tools', 'level': 2, 'reset': true});
      expect(levels.allows(2, 'routine'), isTrue);
      expect((await tools.call('voice', {'action': 'level_tools', 'level': 1, 'tools': <String>[]})).text,
          'ok: level 1 may use none of Minerva\'s tools');
      expect((await tools.call('voice', {'action': 'list'})).text, contains('Level 1 (conversation and web search) may use: none'));
      expect((await tools.call('voice', {'action': 'shout'})).isError, isTrue);
    });

    test('voice list includes phone samples when present and omits when zero', () async {
      for (var i = 0; i < VoiceProfile.enrollSamples; i++) {
        owner.hear(vec(0), 2);
      }
      expect((await tools.call('voice', {'action': 'list'})).text, isNot(contains('(phone:')));
      owner.hear(vec(0), 2, channel: VoiceChannel.phone);
      expect((await tools.call('voice', {'action': 'list'})).text, contains('(phone: 1)'));
    });
  });
}
