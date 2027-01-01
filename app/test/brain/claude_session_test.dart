import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/claude_session.dart';

/// A session with no process: what it writes is kept, and Claude Code's lines are fed to it by
/// hand, as `claude -p --output-format stream-json` prints them.
(ClaudeSession, List<Map<String, Object?>>) _session() {
  final written = <Map<String, Object?>>[];
  final s = ClaudeSession(model: 'opus', systemPrompt: '', mcpUrl: '', workDir: '/tmp', sessionId: 'sid')
    ..debugWrite = written.add;
  return (s, written);
}

Future<List<BrainEvent>> _feed(ClaudeSession s, List<Map<String, Object?>> lines) async {
  final events = <BrainEvent>[];
  final sub = s.events.listen(events.add);
  for (final l in lines) {
    s.onLine(jsonEncode(l));
  }
  await Future<void>.delayed(Duration.zero);
  await sub.cancel();
  return events;
}

Map<String, Object?> _assistant(String model, {int input = 0, int created = 0, int read = 0, int output = 0}) => {
  'type': 'assistant',
  'parent_tool_use_id': null,
  'message': {
    'model': model,
    'content': [
      {'type': 'text', 'text': 'Hola'},
    ],
    'usage': {
      'input_tokens': input,
      'cache_creation_input_tokens': created,
      'cache_read_input_tokens': read,
      'output_tokens': output,
    },
  },
};

Map<String, Object?> _result({String? localCommand, String result = 'Hola'}) => {
  'type': 'result',
  'subtype': 'success',
  'is_error': false,
  'result': result,
  'local_command': ?localCommand,
  'modelUsage': {
    'claude-haiku-5-5': {'contextWindow': 200000},
    'claude-opus-5-5': {'contextWindow': 1000000},
  },
};

String? _text(Map<String, Object?> msg) =>
    msg['type'] == 'user' ? (((msg['message'] as Map)['content'] as List).first as Map)['text'] as String : null;

void main() {
  test('context use: the latest main call of the model, of the window Claude Code compacts at', () async {
    final (s, _) = _session();
    expect(s.contextUse, isNull);
    s.busy = true;
    await _feed(s, [
      _assistant('claude-opus-5-5', input: 3, created: 1000, read: 20000, output: 50),
      _assistant('claude-opus-5-5', input: 2, created: 500, read: 60000, output: 100),
      // A subagent's call and Claude Code's own messages are not the conversation's context.
      {..._assistant('claude-haiku-5-5', read: 90000), 'parent_tool_use_id': 'tool-1'},
      _assistant('<synthetic>'),
      _result(),
    ]);
    final use = s.contextUse!;
    expect((use.tokens, use.window), (60602, 100000));
    expect(use.fraction, closeTo(0.606, 0.001));
    expect(use.toString(), '61% (60k of 100k tokens)');
  });

  test('the window: the model\'s, else the largest; autocompact sizes', () {
    final usage = {
      'claude-haiku-5-5': {'contextWindow': 200000},
      'claude-opus-5-5': {'contextWindow': 1000000},
    };
    expect(ClaudeSession.contextWindowOf(usage, 'claude-haiku-5-5'), 200000);
    expect(ClaudeSession.contextWindowOf(usage, null), 1000000);
    expect(ClaudeSession.contextWindowOf(null, 'x'), isNull);
    expect(ClaudeSession.autocompactTokens('100k'), 100000);
    expect(ClaudeSession.autocompactTokens('1M'), 1000000);
    expect(ClaudeSession.autocompactTokens('auto'), isNull);
  });

  test('compact sends /compact between turns only, and its end is no turn', () async {
    final (s, written) = _session();
    s.busy = true;
    expect(s.compact(), isFalse, reason: 'a turn is running');
    await _feed(s, [_assistant('claude-opus-5-5', read: 70000), _result()]);
    expect(s.busy, isFalse);
    expect(s.compact(), isTrue);
    expect(s.compact(), isFalse, reason: 'already compacting');
    expect(_text(written.last), '/compact');
    final events = await _feed(s, [
      {'type': 'system', 'subtype': 'status', 'status': 'compacting'},
      {'type': 'system', 'subtype': 'status', 'status': null, 'compact_result': 'success'},
      {
        'type': 'system',
        'subtype': 'compact_boundary',
        'compact_metadata': {'trigger': 'manual', 'pre_tokens': 70000, 'post_tokens': 4000},
      },
      _result(localCommand: 'compact', result: ''),
    ]);
    expect(events.whereType<TurnDone>(), isEmpty);
    expect([for (final e in events.whereType<Compacting>()) e.active], [true, false]);
    final done = events.whereType<Compacted>().single;
    expect((done.ok, done.before, done.after, done.error), (true, 70000, 4000, null));
    expect(s.contextUse, isNull, reason: 'known again at the next turn');
    expect(s.busy, isFalse);
  });

  test('a compaction that fails says why', () async {
    final (s, _) = _session();
    expect(s.compact(), isTrue);
    final events = await _feed(s, [
      {'type': 'system', 'subtype': 'status', 'status': 'compacting'},
      {
        'type': 'system',
        'subtype': 'status',
        'status': null,
        'compact_result': 'failed',
        'compact_error': 'Not enough messages to compact.',
      },
      _assistant('<synthetic>'),
      _result(localCommand: 'compact', result: 'Not enough messages to compact.'),
    ]);
    final done = events.whereType<Compacted>().single;
    expect((done.ok, done.error), (false, 'Not enough messages to compact.'));
    expect(events.whereType<TurnDone>(), isEmpty);
  });

  test('a message sent while compacting cancels it and goes right after', () async {
    final (s, written) = _session();
    expect(s.compact(), isTrue);
    await s.send('¿Qué hora es?');
    expect(s.busy, isTrue);
    expect(written.last['type'], 'control_request', reason: 'the compaction is interrupted');
    expect(written.where((m) => _text(m) == '¿Qué hora es?'), isEmpty, reason: 'held until it ends');
    var events = await _feed(s, [
      {'type': 'system', 'subtype': 'status', 'status': null, 'compact_result': 'failed', 'compact_error': 'aborted'},
      _result(localCommand: 'compact', result: ''),
    ]);
    expect(events.whereType<Compacted>().single.ok, isFalse);
    expect(events.whereType<TurnDone>(), isEmpty);
    expect(_text(written.last), '¿Qué hora es?');
    expect(s.busy, isTrue);
    events = await _feed(s, [_assistant('claude-opus-5-5', read: 10000), _result(result: 'Las diez.')]);
    expect(events.whereType<TurnDone>().single.result, 'Las diez.');
    expect(s.busy, isFalse);
  });

  test('interrupting a message held behind a compaction drops it', () async {
    final (s, written) = _session();
    expect(s.compact(), isTrue);
    await s.send('Hola');
    final events = <BrainEvent>[];
    final sub = s.events.listen(events.add);
    s.interrupt();
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<TurnDone>().single.interrupted, isTrue);
    expect(s.busy, isFalse);
    await _feed(s, [_result(localCommand: 'compact', result: '')]);
    expect(written.where((m) => _text(m) == 'Hola'), isEmpty);
    await sub.cancel();
  });

  test('buildSessionArgs forks once, then resumes the forked session id after init or persistence', () {
    final s = ClaudeSession(
      model: 'opus',
      systemPrompt: '',
      mcpUrl: '',
      workDir: '/tmp',
      sessionId: 'sid-new',
      forkFromSessionId: 'sid-old',
    );
    expect(s.currentSessionId, 'sid-new');
    // Source exists, new does not -> --resume <old> --fork-session --session-id <new>.
    expect(
      s.buildSessionArgs(exists: (id) => id == 'sid-old'),
      ['--resume', 'sid-old', '--fork-session', '--session-id', 'sid-new'],
    );
    // Source missing -> fresh --session-id <new>.
    expect(s.buildSessionArgs(exists: (_) => false), ['--session-id', 'sid-new']);
    // New session already on disk -> --resume <new> and clears forkFromSessionId.
    expect(s.buildSessionArgs(exists: (id) => id == 'sid-new' || id == 'sid-old'), ['--resume', 'sid-new']);
    expect(s.forkFromSessionId, isNull);
  });

  test('system/init clears forkFromSessionId and syncs sessionId callback; disableCrashRetry toggles flag', () async {
    String? synced;
    final s = ClaudeSession(
      model: 'opus',
      systemPrompt: '',
      mcpUrl: '',
      workDir: '/tmp',
      sessionId: 'sid-req',
      forkFromSessionId: 'sid-old',
      onSessionId: (id) => synced = id,
    );
    expect(s.allowCrashRetry, isTrue);
    s.disableCrashRetry();
    expect(s.allowCrashRetry, isFalse);

    await _feed(s, [
      {'type': 'system', 'subtype': 'init', 'session_id': 'sid-actual'},
    ]);
    expect(s.forkFromSessionId, isNull);
    expect(s.sessionId, 'sid-actual');
    expect(s.currentSessionId, 'sid-actual');
    expect(synced, 'sid-actual');
  });

}
