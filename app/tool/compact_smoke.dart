// ignore_for_file: avoid_print
// Smoke test: compacting a real Claude Code conversation between turns (what IdleCompaction does),
// and a message sent during a compaction canceling it and getting its answer.
// Run: dart run tool/compact_smoke.dart
import 'dart:async';
import 'dart:io';

import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/claude_session.dart';
import 'package:minerva/mcp/display_mcp_server.dart';

Future<void> main() async {
  final mcp = DisplayMcpServer(tools: const [], handler: (_, _) => const ToolResult('ok'));
  await mcp.start();
  final claude = ClaudeSession(
    model: 'haiku',
    systemPrompt: 'Answer briefly.',
    mcpUrl: mcp.url,
    workDir: '${Directory.systemTemp.path}/minerva-compact-smoke',
    sessionId: ClaudeSession.newSessionId(),
  );
  final t0 = DateTime.now();
  String at() => '${DateTime.now().difference(t0).inMilliseconds} ms';
  claude.events.listen((e) {
    switch (e) {
      case Compacting():
        print('[${at()}] compacting: ${e.active}');
      case Compacted():
        print('[${at()}] compacted: ok=${e.ok} ${e.before} → ${e.after} ${e.error ?? ''}');
      case TurnDone():
        print('[${at()}] turn done: interrupted=${e.interrupted} error=${e.error} "${e.result}"');
      default:
    }
  });
  Future<T> next<T extends BrainEvent>() => claude.events.firstWhere((e) => e is T).then((e) => e as T);
  var ok = true;

  await claude.start();
  for (final q in ['Write 200 words about the sea.', 'Now 200 words about mountains.']) {
    final done = next<TurnDone>();
    await claude.send(q);
    await done;
  }
  print('context: ${claude.contextUse}');
  ok &= claude.contextUse != null;

  var compacted = next<Compacted>();
  ok &= claude.compact();
  final first = await compacted;
  ok &= first.ok && claude.contextUse == null;

  // A message in the middle of a compaction: the compaction is canceled and the message answered.
  for (final q in ['Tell me a long story about a lighthouse keeper.', 'And another one about a baker.']) {
    final done = next<TurnDone>();
    await claude.send(q);
    await done;
  }
  compacted = next<Compacted>();
  ok &= claude.compact();
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  final answered = next<TurnDone>();
  await claude.send('What was the first thing I asked you? One sentence.');
  final second = await compacted;
  final reply = await answered;
  print('canceled: ${!second.ok} (${second.error}); answered: "${reply.result}"');
  ok &= !reply.interrupted && reply.error == null && reply.result.isNotEmpty && !claude.busy;

  claude.dispose();
  await mcp.stop();
  print(ok ? 'OK' : 'FAILED');
  exit(ok ? 0 : 1);
}
