import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/gemini_computer_session.dart';
import 'package:minerva/brain/omlx_session.dart';
import 'package:minerva/computer/computer.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/computer/user_activity_guard.dart';
import 'package:minerva/mcp/display_mcp_server.dart';

class _FakeClock {
  _FakeClock([DateTime? initial]) : current = initial ?? DateTime.utc(2026, 12, 29, 12, 0, 0);

  DateTime current;
  final waited = <Duration>[];
  void Function(Duration elapsed, DateTime now)? onAdvance;

  DateTime now() => current;

  Future<void> wait(Duration d) async {
    waited.add(d);
    current = current.add(d);
    onAdvance?.call(d, current);
  }
}

class _FakeActivitySource implements UserActivitySource {
  _FakeActivitySource(this._clock);

  final _FakeClock _clock;
  int seq = 0;
  DateTime lastEvent = DateTime.utc(2026, 12, 29, 11, 59, 0);
  final _events = <({int seq, String kind})>[];
  bool started = false;
  bool stopped = false;
  bool unsupported = false;
  int startCalls = 0;
  int stopCalls = 0;
  int queryCalls = 0;

  void human(String kind, {DateTime? at}) {
    seq++;
    lastEvent = at ?? _clock.current;
    _events.add((seq: seq, kind: kind));
  }

  UserActivitySnapshot _snap(int? sinceSeq) {
    final threshold = sinceSeq ?? 0;
    final kinds = <String>[];
    for (final ev in _events) {
      if (ev.seq > threshold && !kinds.contains(ev.kind)) {
        kinds.add(ev.kind);
      }
    }
    final diff = _clock.current.difference(lastEvent);
    return UserActivitySnapshot(
      seq: seq,
      idle: diff.isNegative ? Duration.zero : diff,
      kinds: kinds,
      monitoring: started && !stopped,
      mode: 'listenOnly',
    );
  }

  @override
  Future<UserActivitySnapshot?> start() async {
    startCalls++;
    if (unsupported) return null;
    started = true;
    return _snap(null);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    stopped = true;
  }

  @override
  Future<UserActivitySnapshot?> query({int? sinceSeq}) async {
    queryCalls++;
    if (unsupported) return null;
    return _snap(sinceSeq);
  }
}

class _MissingActivityComputer extends Computer {
  @override
  Future<UserActivitySnapshot?> startActivityMonitor() async => null;

  @override
  Future<UserActivitySnapshot?> userActivity({int? sinceSeq}) async => null;

  @override
  Future<void> stopActivityMonitor() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(Computer.channelName);

  Map<String, Object?> shot(int width, int height, {int tag = 1}) => {
        'jpeg': Uint8List.fromList([0xff, 0xd8, 0xff, tag]),
        'width': width,
        'height': height,
        'originX': 0.0,
        'originY': 0.0,
        'scale': 1.0,
      };

  Map<String, Object?> treeData(String title, {int count = 5}) => {
        'text': [
          'Safari window "$title"',
          for (var i = 1; i <= count; i++) '[$i] button "Item $i"',
        ].join('\n'),
        'count': count,
        'app': 'Safari',
        'pid': 7,
      };

  group('UserActivityGuard', () {
    test('proceeds immediately without waiting when user is idle and seq unchanged', () async {
      final clock = _FakeClock();
      final source = _FakeActivitySource(clock);
      final guard = UserActivityGuard(source: source, now: clock.now, wait: clock.wait);

      final outcome = await guard.beforeAction();
      expect(outcome.decision, YieldDecision.proceed);
      expect(outcome.waited, isFalse);
      expect(outcome.userInteracted, isFalse);
      expect(outcome.baselineSeq, 0);
      expect(clock.waited, isEmpty);
      expect(source.startCalls, 1);
    });

    test('debounces repeated human events until full idle threshold passes', () async {
      final clock = _FakeClock();
      final source = _FakeActivitySource(clock);
      final transitions = <(bool, List<String>)>[];
      final guard = UserActivityGuard(
        source: source,
        idleThreshold: const Duration(milliseconds: 2800),
        pollInterval: const Duration(milliseconds: 500),
        onYieldChange: (yielding, kinds) => transitions.add((yielding, kinds)),
        now: clock.now,
        wait: clock.wait,
      );

      await guard.ensureStarted();
      source.human('mouse'); // t = 0

      // Keep interrupting before 2.8 s elapses: click at 1.0 s, keyboard at 2.5 s.
      var clicked = false;
      var typed = false;
      final startTime = clock.current;
      clock.onAdvance = (_, now) {
        final elapsed = now.difference(startTime);
        if (!clicked && elapsed >= const Duration(milliseconds: 1000)) {
          clicked = true;
          source.human('click');
        } else if (!typed && elapsed >= const Duration(milliseconds: 2500)) {
          typed = true;
          source.human('keyboard');
        }
      };

      final outcome = await guard.beforeAction();
      expect(outcome.decision, YieldDecision.reobserve);
      expect(outcome.waited, isTrue);
      expect(outcome.userInteracted, isTrue);
      expect(outcome.kinds, ['mouse', 'click', 'keyboard']);
      // Must wait until at least 2.5 s + 2.8 s = 5.3 s.
      final totalWaited = clock.current.difference(startTime);
      expect(totalWaited, greaterThanOrEqualTo(const Duration(milliseconds: 5300)));
      expect(transitions.first.$1, isTrue);
      expect(transitions.last.$1, isFalse);
      expect(transitions.last.$2, ['mouse', 'click', 'keyboard']);
    });

    test('pre-session idle finishing without new events proceeds without reobserve', () async {
      final clock = _FakeClock();
      final source = _FakeActivitySource(clock);
      // User moved mouse 0.5 s before monitor started (seq stays 0).
      source.lastEvent = clock.current.subtract(const Duration(milliseconds: 500));
      final guard = UserActivityGuard(
        source: source,
        idleThreshold: const Duration(milliseconds: 2800),
        pollInterval: const Duration(milliseconds: 500),
        now: clock.now,
        wait: clock.wait,
      );

      final outcome = await guard.beforeAction();
      expect(outcome.decision, YieldDecision.proceed);
      expect(outcome.waited, isTrue);
      expect(outcome.userInteracted, isFalse);
      expect(clock.current.difference(DateTime.utc(2026, 12, 29, 12, 0, 0)), const Duration(milliseconds: 2300));
    });

    test('times out cleanly when user stays active past maxWait', () async {
      final clock = _FakeClock();
      final source = _FakeActivitySource(clock);
      clock.onAdvance = (_, _) => source.human('mouse');
      final guard = UserActivityGuard(
        source: source,
        idleThreshold: const Duration(milliseconds: 2800),
        pollInterval: const Duration(milliseconds: 500),
        maxWait: const Duration(seconds: 2),
        now: clock.now,
        wait: clock.wait,
      );

      await guard.ensureStarted();
      source.human('mouse');
      final outcome = await guard.beforeAction();
      expect(outcome.decision, YieldDecision.timedOut);
      expect(outcome.waited, isTrue);
    });

    test('dispose cancels an in-flight wait immediately and calls source.stop()', () async {
      final clock = _FakeClock();
      final source = _FakeActivitySource(clock);
      final stuckWait = Completer<void>();
      final guard = UserActivityGuard(
        source: source,
        now: clock.now,
        wait: (_) => stuckWait.future,
      );

      await guard.ensureStarted();
      source.human('keyboard');
      final future = guard.beforeAction();
      await Future<void>.delayed(Duration.zero);
      await guard.dispose();
      final outcome = await future;
      expect(outcome.decision, YieldDecision.cancelled);
      expect(source.stopCalls, 1);
    });

    test('degrades cleanly when source is unsupported', () async {
      final guard = UserActivityGuard(source: ComputerUserActivitySource(_MissingActivityComputer()));
      expect(await guard.ensureStarted(), isFalse);
      expect((await guard.beforeAction()).decision, YieldDecision.proceed);
      expect((await guard.beforeObservation()).decision, YieldDecision.proceed);
      await guard.dispose();
    });
  });

  group('ComputerTools yielding and re-observation', () {
    late _FakeClock clock;
    late _FakeActivitySource source;
    late List<MethodCall> calls;
    late Map<String, Object? Function(MethodCall)> replies;
    late ComputerTools tools;

    setUp(() {
      clock = _FakeClock();
      source = _FakeActivitySource(clock);
      calls = [];
      replies = {
        'screenshot': (_) => shot(1000, 600, tag: 1),
        'tree': (_) => treeData('Initial', count: 5),
        'elementAt': (_) => {'line': 'button "OK"', 'app': 'Safari', 'pid': 7},
        'click': (_) => 'clicked',
        'type': (_) => 'typed 2 characters',
        'key': (_) => 'pressed return',
        'scroll': (_) => 'scrolled',
        'open': (_) => 'opened',
        'activate': (_) => 'activated',
        'apps': (_) => [
              {'name': 'Safari', 'pid': 7, 'bundleId': 'com.apple.Safari', 'active': true},
            ],
        'windows': (_) => [
              {'id': 1, 'app': 'Safari', 'pid': 7, 'title': 'Initial', 'x': 0, 'y': 0, 'w': 1000, 'h': 600},
            ],
      };
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
        calls.add(c);
        final fn = replies[c.method];
        if (fn == null) throw MissingPluginException();
        return fn(c);
      });
      tools = ComputerTools(
        settle: Duration.zero,
        look: Duration.zero,
        interStep: Duration.zero,
        activitySource: source,
        idleThreshold: const Duration(milliseconds: 2800),
        activityPollInterval: const Duration(milliseconds: 500),
        now: clock.now,
        wait: clock.wait,
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });

    Iterable<MethodCall> callsOf(String method) => calls.where((c) => c.method == method);

    test('already-idle human interaction after screen prevents blind click/zoom and refreshes screenshot', () async {
      await tools.call('screen', {});
      expect(callsOf('screenshot'), hasLength(1));

      // User moves mouse and clicks while the model is thinking, then goes idle for 5 s.
      source.human('mouse');
      source.human('click');
      clock.current = clock.current.add(const Duration(seconds: 5));
      replies['screenshot'] = (_) => shot(1000, 600, tag: 2);

      final clickRes = await tools.call('click', {'x': 100, 'y': 100});
      expect(clickRes.isError, isFalse);
      expect(clickRes.yielded, isTrue);
      expect(clickRes.text, contains('NOT executed'));
      expect(clickRes.text, contains('mouse, click'));
      expect(clickRes.jpeg?.last, 2);
      expect(callsOf('click'), isEmpty);

      // Zoom on stale pixels is also blocked and re-observed.
      source.human('scroll');
      clock.current = clock.current.add(const Duration(seconds: 5));
      replies['screenshot'] = (_) => shot(1000, 600, tag: 3);
      final zoomRes = await tools.call('zoom', {
        'region': [0, 0, 200, 200],
      });
      expect(zoomRes.yielded, isTrue);
      expect(zoomRes.jpeg?.last, 3);
    });

    test('ui_tree mode refreshes tree on yield and falls back to screenshot when < 5 elements', () async {
      await tools.call('ui_tree', {});
      source.human('keyboard');
      clock.current = clock.current.add(const Duration(seconds: 4));
      replies['tree'] = (_) => treeData('After Jairo', count: 6);

      final res = await tools.call('type_text', {'index': 1, 'text': 'hi'});
      expect(res.yielded, isTrue);
      expect(res.text, contains('After Jairo'));
      expect(res.text, contains('[6] button "Item 6"'));
      expect(res.jpeg, isNull);
      expect(callsOf('type'), isEmpty);

      // Now ui_tree drops below 5 elements: re-observation also takes a screenshot.
      source.human('click');
      clock.current = clock.current.add(const Duration(seconds: 4));
      replies['tree'] = (_) => treeData('Canvas', count: 2);
      replies['screenshot'] = (_) => shot(1000, 600, tag: 9);

      final res2 = await tools.call('click', {'index': 1});
      expect(res2.yielded, isTrue);
      expect(res2.text, contains('Canvas'));
      expect(res2.text, contains('few accessible elements'));
      expect(res2.jpeg?.last, 9);
      expect(callsOf('click'), isEmpty);
    });

    test('combined mode refreshes both ui_tree and screenshot', () async {
      await tools.call('screen', {});
      await tools.call('ui_tree', {});
      source.human('click');
      clock.current = clock.current.add(const Duration(seconds: 4));
      replies['tree'] = (_) => treeData('Combined', count: 5);
      replies['screenshot'] = (_) => shot(1000, 600, tag: 7);

      final res = await tools.call('press_key', {'combo': 'return'});
      expect(res.yielded, isTrue);
      expect(res.text, contains('Combined'));
      expect(res.text, contains('Screenshot of the main display'));
      expect(res.jpeg?.last, 7);
      expect(callsOf('key'), isEmpty);
    });

    test('mid-action user_active yields until idle, re-observes and warns not to assume completion', () async {
      await tools.call('screen', {});
      replies['click'] = (c) {
        final args = c.arguments as Map;
        expect(args['baselineSeq'], 0);
        source.human('mouse');
        throw PlatformException(code: 'user_active', message: 'The user is interacting with the screen');
      };
      replies['screenshot'] = (_) => shot(1000, 600, tag: 4);

      final beforeWait = clock.current;
      final res = await tools.call('click', {'x': 50, 'y': 50});
      expect(res.isError, isFalse);
      expect(res.yielded, isTrue);
      expect(res.text, contains('Do not assume "click" completed'));
      expect(res.jpeg?.last, 4);
      expect(clock.current.difference(beforeWait), greaterThanOrEqualTo(const Duration(milliseconds: 2800)));
    });

    test('batch stops before step 1, between steps, and mid-step on user_active', () async {
      await tools.call('screen', {});

      // 1. Before step 1.
      source.human('keyboard');
      clock.current = clock.current.add(const Duration(seconds: 4));
      final b1 = await tools.call('batch', {
        'steps': [
          {'action': 'click', 'args': {'x': 10, 'y': 10}},
          {'action': 'type_text', 'args': {'text': 'hi'}},
        ],
      });
      expect(b1.yielded, isTrue);
      expect(b1.text, contains('NOT executed'));
      expect(callsOf('click'), isEmpty);
      expect(callsOf('type'), isEmpty);

      // 2. Between steps 1 and 2.
      replies['click'] = (_) {
        source.human('scroll');
        return 'clicked';
      };
      final b2 = await tools.call('batch', {
        'steps': [
          {'action': 'click', 'args': {'x': 10, 'y': 10}},
          {'action': 'type_text', 'args': {'text': 'hi'}},
        ],
      });
      expect(b2.yielded, isTrue);
      expect(b2.text, contains('Earlier steps completed'));
      expect(b2.text, contains('Remaining steps (starting with "type_text") were NOT executed'));
      expect(callsOf('click'), hasLength(1));
      expect(callsOf('type'), isEmpty);

      // 3. Mid-step user_active inside batch.
      replies['click'] = (_) => 'clicked';
      replies['type'] = (_) {
        source.human('keyboard');
        throw PlatformException(code: 'user_active', message: 'busy');
      };
      final b3 = await tools.call('batch', {
        'steps': [
          {'action': 'click', 'args': {'x': 10, 'y': 10}},
          {'action': 'type_text', 'args': {'text': 'hi'}},
          {'action': 'press_key', 'args': {'combo': 'return'}},
        ],
      });
      expect(b3.yielded, isTrue);
      expect(b3.text, contains('while running "type_text"'));
      expect(b3.text, contains('do not assume "type_text" completed'));
      expect(callsOf('key'), isEmpty);
    });

    test('queued concurrent actions are skipped when an earlier action yields', () async {
      await tools.call('screen', {});
      source.human('mouse');
      clock.current = clock.current.add(const Duration(seconds: 4));

      final first = tools.call('click', {'x': 10, 'y': 10});
      final second = tools.call('press_key', {'combo': 'return'});
      final results = await Future.wait([first, second]);

      expect(results[0].yielded, isTrue);
      expect(results[1].yielded, isTrue);
      expect(results[1].text, contains('Skipped because an earlier action paused'));
      expect(callsOf('click'), isEmpty);
      expect(callsOf('key'), isEmpty);
    });

    test('screen and ui_tree wait for idle and include note; apps/windows do not advance observedSeq', () async {
      await tools.call('screen', {});
      source.human('click');
      clock.current = clock.current.add(const Duration(seconds: 4));

      // apps and windows must not mark the interaction as observed.
      expect((await tools.call('apps', {})).isError, isFalse);
      expect((await tools.call('windows', {})).isError, isFalse);

      final blocked = await tools.call('click', {'x': 10, 'y': 10});
      expect(blocked.yielded, isTrue);

      // Now simulate active typing during screen observation.
      source.human('keyboard');
      final beforeObs = clock.current;
      final obs = await tools.call('screen', {});
      expect(obs.isError, isFalse);
      expect(obs.yielded, isFalse);
      expect(obs.text, contains('the user interacted with the screen (keyboard)'));
      expect(clock.current.difference(beforeObs), greaterThanOrEqualTo(const Duration(milliseconds: 2800)));

      // After observing, next action proceeds immediately.
      final next = await tools.call('click', {'x': 10, 'y': 10});
      expect(next.yielded, isFalse);
      expect(callsOf('click'), hasLength(1));
    });

    test('falls back cleanly on MissingPluginException for activity channel', () async {
      final plain = ComputerTools(settle: Duration.zero, look: Duration.zero);
      await plain.startActivityMonitor();
      final s = await plain.call('screen', {});
      expect(s.isError, isFalse);
      final c = await plain.call('click', {'x': 10, 'y': 10});
      expect(c.isError, isFalse);
      expect(c.yielded, isFalse);
      await plain.dispose();
    });
  });

  group('Session turn-skipping after yield', () {
    test('GeminiComputerSession skips remaining calls in turn and does not escalate on retry', () async {
      final handled = <String>[];
      final bodies = <Map<String, dynamic>>[];
      var callNo = 0;

      final session = GeminiComputerSession(
        apiKey: 'test-key',
        model: 'gemini-4-hydrogen-low',
        systemPrompt: 'sys',
        tools: const [
          McpTool('click', 'click', {'type': 'object', 'properties': {}}),
          McpTool('type_text', 'type', {'type': 'object', 'properties': {}}),
        ],
        handler: (name, args) {
          handled.add(name);
          if (handled.length == 1) {
            return const ToolResult('Paused and refreshed screen', yielded: true);
          }
          return const ToolResult('ok');
        },
        postJson: (uri, headers, body) async {
          bodies.add((jsonDecode(body) as Map).cast<String, dynamic>());
          callNo++;
          if (callNo == 1) {
            return (
              status: 200,
              body: jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'role': 'model',
                      'parts': [
                        {'functionCall': {'name': 'click', 'args': {'x': 10, 'y': 20}}},
                        {'functionCall': {'name': 'type_text', 'args': {'text': 'hello'}}},
                      ],
                    },
                  },
                ],
              }),
            );
          }
          if (callNo == 2) {
            // Retry the exact same click after reviewing updated state: must stay on fastModel!
            return (
              status: 200,
              body: jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'role': 'model',
                      'parts': [
                        {'functionCall': {'name': 'click', 'args': {'x': 10, 'y': 20}}},
                      ],
                    },
                  },
                ],
              }),
            );
          }
          return (
            status: 200,
            body: jsonEncode({
              'candidates': [
                {
                  'content': {
                    'role': 'model',
                    'parts': [{'text': 'Done'}],
                  },
                },
              ],
            }),
          );
        },
      );

      final done = Completer<void>();
      session.events.listen((e) {
        if (e.runtimeType.toString() == 'TurnDone' && !done.isCompleted) done.complete();
      });
      await session.send('do it');
      await done.future;

      expect(handled, ['click', 'click']);
      expect(session.escalated, isFalse);
      final contents = bodies[1]['contents'] as List;
      final parts = (contents.last as Map)['parts'] as List;
      final secondResp = ((parts[1] as Map)['functionResponse'] as Map)['response'] as Map;
      expect(secondResp['result'], contains('Skipped: an earlier action in this turn paused'));
      session.dispose();
    });

    test('OmlxSession skips remaining calls in turn after a yielded result', () async {
      final handled = <String>[];
      final recordedMessages = <List<dynamic>>[];
      var reqNo = 0;

      final session = OmlxSession(
        config: OmlxConfig(baseUrl: 'http://127.0.0.1:8000/v1', apiKey: 'k'),
        model: 'Muse-Glimmer-1.5-30B-oQ4e',
        systemPrompt: 'sys',
        tools: const [
          McpTool('click', 'click', {'type': 'object', 'properties': {}}),
          McpTool('type_text', 'type', {'type': 'object', 'properties': {}}),
        ],
        handler: (name, args) {
          handled.add(name);
          return const ToolResult('Paused and refreshed screen', yielded: true);
        },
        streamPost: (uri, headers, body) async {
          final decoded = jsonDecode(body) as Map;
          recordedMessages.add(decoded['messages'] as List);
          reqNo++;
          final chunks = reqNo == 1
              ? Stream<String>.fromIterable([
                  'data: ${jsonEncode({
                    'choices': [
                      {
                        'delta': {
                          'tool_calls': [
                            {'index': 0, 'id': 'c1', 'function': {'name': 'click', 'arguments': '{}'}},
                            {'index': 1, 'id': 'c2', 'function': {'name': 'type_text', 'arguments': '{"text":"x"}'}},
                          ],
                        },
                      },
                    ],
                  })}\n\n'
                  'data: ${jsonEncode({
                    'choices': [
                      {'delta': {}, 'finish_reason': 'tool_calls'},
                    ],
                  })}\n\n'
                  'data: [DONE]\n\n',
                ])
              : Stream<String>.fromIterable([
                  'data: ${jsonEncode({
                    'choices': [
                      {'delta': {'content': 'Done'}, 'finish_reason': 'stop'},
                    ],
                  })}\n\n'
                  'data: [DONE]\n\n',
                ]);
          return (status: 200, chunks: chunks, errorBody: null);
        },
      );

      final done = Completer<void>();
      session.events.listen((e) {
        if (e.runtimeType.toString() == 'TurnDone' && !done.isCompleted) done.complete();
      });
      await session.send('go');
      await done.future;

      expect(handled, ['click']);
      final msgs = recordedMessages[1];
      final secondToolMsg = msgs.lastWhere((m) => m is Map && m['tool_call_id'] == 'c2') as Map;
      expect(secondToolMsg['content'], contains('Skipped: an earlier action in this turn paused'));
      session.dispose();
    });
  });

  test('UserActivitySnapshot.fromMap clamps and parses safely', () {
    final s = UserActivitySnapshot.fromMap({
      'seq': 42,
      'idleMs': 2850,
      'kinds': ['mouse', 'keyboard'],
      'monitoring': true,
      'mode': 'listenOnly',
    });
    expect(s.seq, 42);
    expect(s.idle, const Duration(milliseconds: 2850));
    expect(s.kinds, ['mouse', 'keyboard']);
    expect(s.monitoring, isTrue);
    expect(s.mode, 'listenOnly');
    expect(s.unsupported, isFalse);
  });

  test('UserActivityGuard.describeKinds uses canonical order and fallback', () {
    expect(UserActivityGuard.describeKinds([]), 'input');
    expect(UserActivityGuard.describeKinds(['keyboard', 'mouse', 'scroll', 'click']), 'mouse, click, scroll, keyboard');
    expect(UserActivityGuard.describeKinds(['click', 'custom']), 'click, custom');
  });

}
