import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/brain/untrusted.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/mcp/tool_catalog.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/voice/voice_levels.dart';
import 'package:minerva/workers/phone_call_worker.dart';
import 'package:minerva/workers/workers.dart';

/// In-memory fake [Process] for testing `phone_call` workers without spawning hardware or Python.
class _FakeProcess implements Process {
  _FakeProcess() {
    _stdin = IOSink(_stdinController.sink);
    _stdinController.stream.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      stdinLines.add(line);
      onStdinLine?.call(line);
    });
  }

  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _stdinController = StreamController<List<int>>();
  late final IOSink _stdin;
  final stdinLines = <String>[];
  void Function(String line)? onStdinLine;
  final _exitCode = Completer<int>();
  final signals = <ProcessSignal>[];
  bool _closed = false;

  void emitStdout(String text) {
    if (!_closed) _stdout.add(utf8.encode(text));
  }

  void emitStderrLine(String line) {
    if (!_closed) _stderr.add(utf8.encode('$line\n'));
  }

  Future<void> exit(int code) async {
    if (_closed) return;
    _closed = true;
    await _stdout.close();
    await _stderr.close();
    if (!_exitCode.isCompleted) _exitCode.complete(code);
  }

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    return true;
  }

  @override
  int get pid => 4242;

  @override
  IOSink get stdin => _stdin;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;
}

class _LaunchRecord {
  _LaunchRecord(this.executable, this.arguments, this.environment, this.process);
  final String executable;
  final List<String> arguments;
  final Map<String, String>? environment;
  final _FakeProcess process;
}

void main() {
  late Directory tmp;
  late Store store;
  late Workers workers;
  late List<String> notices;
  late List<_LaunchRecord> launches;
  String? apiKey;
  String language = 'es';
  bool hardwareAvailable = true;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-phone-call-test');
    store = Store.memory(tmp.path);
    notices = [];
    launches = [];
    apiKey = 'test-gemini-key';
    language = 'es';
    hardwareAvailable = true;
    workers = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects'),
      notify: notices.add,
      geminiApiKey: () => apiKey,
      defaultLanguage: () => language,
      phoneCallExecutable: '/fake/bin/minerva-call',
      phoneCallAvailable: () => hardwareAvailable,
      phoneCallStopGrace: const Duration(milliseconds: 120),
    )..startPhoneCallProcess = (exe, args, {environment}) async {
        final proc = _FakeProcess();
        launches.add(_LaunchRecord(exe, args, environment, proc));
        return proc;
      };
  });

  tearDown(() {
    workers.dispose();
    store.close();
    tmp.deleteSync(recursive: true);
  });

  test('hardware absent hides phone_call from Workers, brainTools, ToolCatalog and DisplayMcpServer', () async {
    hardwareAvailable = false;

    expect(workers.tools.map((t) => t.name), isNot(contains('phone_call')));

    final brain = Assistant.brainTools([workers]);
    expect(brain.map((t) => t.name), isNot(contains('phone_call')));
    expect(ToolCatalog.deferredOf(brain), isNot(contains('phone_call')));
    expect(ToolCatalog.promptSection(brain, DisplayMcpServer.loaderHint), isNot(contains('phone_call')));

    final server = DisplayMcpServer(
      tools: brain,
      handler: (_, _) => const ToolResult(''),
      deferred: ToolCatalog.deferredOf(brain),
      loader: true,
    );
    expect(server.tools.map((t) => t.name), isNot(contains('phone_call')));
    expect(server.listed.map((t) => t.name), isNot(contains('phone_call')));

    final denied = await workers.call('phone_call', {
      'to': '+34600112233',
      'goal': 'Test',
      'title': 'Test',
    });
    expect(denied.isError, isTrue);
    expect(denied.text, contains('unavailable'));
    expect(launches, isEmpty);
  });

  test('hardware present exposes phone_call in Workers, brainTools and More tools (deferred)', () {
    hardwareAvailable = true;

    final tool = workers.tools.firstWhere((t) => t.name == 'phone_call');
    final props = tool.inputSchema['properties'] as Map<String, dynamic>;
    expect(tool.description, contains('Gemini Live'));
    expect(tool.description.toLowerCase(), isNot(contains('elevenlabs')));
    expect(tool.inputSchema['required'], ['to', 'goal', 'title']);
    expect(props.keys, containsAll(['to', 'goal', 'title', 'lang', 'model', 'voice', 'max_seconds']));
    expect(props.containsKey('provider'), isFalse);
    expect((props['model'] as Map)['description'], contains('gemini-live-1'));
    expect(ToolCatalog.core, isNot(contains('phone_call')));
    expect(ToolCatalog.deferredNames, contains('phone_call'));

    final brain = Assistant.brainTools([workers]);
    expect(brain.map((t) => t.name), contains('phone_call'));
    expect(ToolCatalog.deferredOf(brain), contains('phone_call'));
    expect(ToolCatalog.promptSection(brain, DisplayMcpServer.loaderHint), contains('- phone_call:'));

    final server = DisplayMcpServer(
      tools: brain,
      handler: (_, _) => const ToolResult(''),
      deferred: ToolCatalog.deferredOf(brain),
      loader: true,
    );
    expect(server.tools.map((t) => t.name), contains('phone_call'));
    expect(server.listed.map((t) => t.name), isNot(contains('phone_call')));
  });

  test('PhoneCallWorker.isAvailable detects minerva-call executable and ESP32 serial port', () {
    final fakeDev = Directory('${tmp.path}/dev')..createSync();
    final fakeBin = File('${tmp.path}/minerva-call');

    // Unrelated /dev entries should never trigger detection.
    File('${fakeDev.path}/cu.Bluetooth-Incoming-Port').createSync();
    File('${fakeDev.path}/cu.debug-console').createSync();

    // Neither binary nor serial port present.
    expect(
      PhoneCallWorker.isAvailable(executable: fakeBin.path, devDir: fakeDev.path, environment: const {}),
      isFalse,
    );

    // Binary exists, but no ESP32 USB-UART serial port.
    fakeBin.writeAsStringSync('#!/bin/sh\n');
    expect(PhoneCallWorker.detectSerialPort(devDir: fakeDev.path, environment: const {}), isNull);
    expect(
      PhoneCallWorker.isAvailable(executable: fakeBin.path, devDir: fakeDev.path, environment: const {}),
      isFalse,
    );

    // Add ESP32 USB-UART device -> now detected.
    final serialPort = File('${fakeDev.path}${Platform.pathSeparator}cu.usbserial-0001')..createSync();
    expect(PhoneCallWorker.detectSerialPort(devDir: fakeDev.path, environment: const {}), serialPort.path);
    expect(
      PhoneCallWorker.isAvailable(executable: fakeBin.path, devDir: fakeDev.path, environment: const {}),
      isTrue,
    );

    // Explicit MINERVA_HFP_PORT pointing to a missing device disables detection.
    expect(
      PhoneCallWorker.isAvailable(
        executable: fakeBin.path,
        devDir: fakeDev.path,
        environment: {PhoneCallWorker.portEnvVar: '${fakeDev.path}/cu.missing'},
      ),
      isFalse,
    );

    // Explicit MINERVA_HFP_PORT pointing to an existing device enables detection even if /dev is empty.
    final customPort = File('${tmp.path}/custom_hfp_port')..createSync();
    expect(
      PhoneCallWorker.isAvailable(
        executable: fakeBin.path,
        devDir: '${tmp.path}/nonexistent-dev',
        environment: {PhoneCallWorker.portEnvVar: customPort.path},
      ),
      isTrue,
    );

    // Serial port present, but executable missing -> unavailable.
    fakeBin.deleteSync();
    expect(
      PhoneCallWorker.isAvailable(executable: fakeBin.path, devDir: fakeDev.path, environment: const {}),
      isFalse,
    );
  });

  test('phone_call is owner-only and withheld on webhook turns', () {
    expect(VoiceLevels.ownerOnly('phone_call'), isTrue);
    final levels = VoiceLevels(get: store.get, set: store.set);
    levels.setOwn(2, {'show', 'phone_call'});
    expect(levels.allows(2, 'phone_call'), isFalse);
    expect(levels.allows(3, 'phone_call'), isTrue);
    expect(Untrusted.webhookTools, isNot(contains('phone_call')));
  });

  test('rejects unsupported providers and accepts explicit provider="gemini"', () async {
    for (final unsupported in ['elevenlabs', 'unknown_provider']) {
      final badProvider = await workers.call('phone_call', {
        'to': '600112233',
        'goal': 'Hola',
        'title': 'Test',
        'provider': unsupported,
      });
      expect(badProvider.isError, isTrue);
      expect(badProvider.text, contains('invalid provider'));
    }

    final gemRes = await workers.call('phone_call', {
      'to': '600112233',
      'goal': 'Prueba Gemini',
      'title': 'Llamada Gemini',
      'provider': 'gemini',
    });
    expect(gemRes.isError, isFalse, reason: gemRes.text);
    expect(gemRes.text, contains('Gemini Live · gemini-live-1'));
    expect(
      launches.single.arguments,
      containsAllInOrder(['--provider', 'gemini', '--model', 'gemini-live-1', '--voice', 'Achernar']),
    );
    expect(launches.single.environment?['GEMINI_API_KEY'], 'test-gemini-key');
    await launches.single.process.exit(0);
    await Future<void>.delayed(const Duration(milliseconds: 30));
  });

  test('defaults to gemini with vault GEMINI_API_KEY, Achernar voice, gemini-live-1 and live progress', () async {
    final r = await workers.call('phone_call', {
      'to': '+34 600-11-22-33',
      'goal': 'Confirmar cita del dentista mañana a las 10',
      'title': 'Llamar al dentista',
    });

    expect(r.isError, isFalse, reason: r.text);
    expect(launches, hasLength(1));
    final launch = launches.single;
    expect(launch.executable, '/fake/bin/minerva-call');
    expect(launch.environment?['GEMINI_API_KEY'], 'test-gemini-key');
    expect(launch.environment?['PYTHONUNBUFFERED'], '1');
    expect(
      launch.arguments,
      [
        '--provider',
        'gemini',
        '--to',
        '+34600112233',
        '--goal',
        'Confirmar cita del dentista mañana a las 10',
        '--lang',
        'es',
        '--model',
        'gemini-live-1',
        '--voice',
        'Achernar',
        '--max-seconds',
        '300',
        '--json',
      ],
    );

    // Visible in runningIds, adHocBoard, list_workers and mobile serialization.
    expect(workers.runningCount, 1);
    final wid = workers.runningIds.single;
    expect(workers.isPhoneCall(wid), isTrue);
    expect(workers.adHocBoard().single.phoneCall, isTrue);
    expect(workers.adHocBoard().single.progress, 'Marcando…');

    final serialized = SentProjects.workerFromJson(SentProjects.workerToJson(workers.adHocBoard().single));
    expect(serialized?.phoneCall, isTrue);
    expect(serialized?.progress, 'Marcando…');

    // Live progress transitions from stderr: Marcando… -> En llamada… -> Colgando…
    launch.process.emitStderrLine('[23:50:01] [hfp] Llamada contestada (call_active)');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(workers.adHocBoard().single.progress, 'En llamada…');

    launch.process.emitStderrLine('[23:50:15] Esperando a que termine la despedida antes de colgar...');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(workers.adHocBoard().single.progress, 'Colgando…');

    // Write a mock transcript JSON + MD and emit final JSON on stdout.
    final jsonFile = File('${tmp.path}/call_1.json')
      ..writeAsStringSync(jsonEncode({
        'turns': [
          {'role': 'remote', 'text': 'Clínica Dental, dígame.', 'offset_s': 1.2},
          {'role': 'minerva', 'text': 'Hola, llamo de parte de Alex para confirmar su cita.', 'offset_s': 3.5},
          {'role': 'remote', 'text': 'Sí, confirmada mañana a las diez.', 'offset_s': 7.1},
        ],
      }));
    final mdFile = File('${tmp.path}/call_1.md')..writeAsStringSync('# Llamada\n');

    launch.process.emitStdout(jsonEncode({
      'ok': true,
      'to': '+34600112233',
      'goal': 'Confirmar cita del dentista mañana a las 10',
      'model': 'gemini-live-1',
      'outcome': 'completed',
      'duration_s': 14.3,
      'summary': 'Cita confirmada para mañana a las 10:00.',
      'dtmf_sent': '',
      'transcript_md': mdFile.path,
      'transcript_json': jsonFile.path,
      'rx_bytes': 40000,
      'tx_bytes': 38000,
    }));
    await launch.process.exit(0);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(workers.runningCount, 0);
    expect(notices, hasLength(1));
    expect(notices.single, startsWith('[worker $wid «Llamar al dentista» finished]'));
    expect(notices.single, contains('Cita confirmada para mañana a las 10:00.'));
    expect(notices.single, contains('Clínica Dental, dígame.'));
    expect(notices.single, contains('confirmada mañana a las diez.'));
    expect(notices.single, contains(mdFile.path));
  });

  test('stop_worker sends SIGTERM for clean hangup and updates progress to Colgando…', () async {
    final startRes = await workers.call('phone_call', {
      'to': '600112233',
      'goal': 'Prueba de colgado',
      'title': 'Llamada de prueba',
    });
    expect(startRes.isError, isFalse);
    final wid = workers.runningIds.single;
    final proc = launches.single.process;

    final stopRes = await workers.call('stop_worker', {'id': wid});
    expect(stopRes.isError, isFalse);
    expect(proc.signals, [ProcessSignal.sigterm]);
    expect(workers.adHocBoard().single.progress, 'Colgando…');

    // Process finishes HANGUP and exits cleanly.
    proc.emitStdout(jsonEncode({
      'ok': false,
      'outcome': 'interrupted',
      'duration_s': 4.0,
      'summary': 'Llamada interrumpida por el usuario.',
    }));
    await proc.exit(1);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(workers.runningCount, 0);
    // Stopped workers do not push an unsolicited failure report.
    expect(notices, isEmpty);
    final st = await workers.call('worker_status', {'id': wid});
    expect(st.text, contains('stopped'));
    expect(st.text, contains('Llamada interrumpida por el usuario.'));
  });

  test('escalates to SIGKILL if process ignores SIGTERM past grace period', () async {
    await workers.call('phone_call', {
      'to': '600112233',
      'goal': 'Colgar forzado',
      'title': 'Llamada bloqueada',
    });
    final wid = workers.runningIds.single;
    final proc = launches.single.process;

    await workers.call('stop_worker', {'id': wid});
    expect(proc.signals, [ProcessSignal.sigterm]);
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(proc.signals, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    await proc.exit(137);
  });

  test('rejects concurrent call, missing API key, invalid number, and message_worker', () async {
    apiKey = null;
    final noKey = await workers.call('phone_call', {'to': '600112233', 'goal': 'Hola', 'title': 'Test'});
    expect(noKey.isError, isTrue);
    expect(noKey.text, contains('gemini.api_key'));

    apiKey = 'test-gemini-key-ok';
    final badNum = await workers.call('phone_call', {'to': 'abc123', 'goal': 'Hola', 'title': 'Test'});
    expect(badNum.isError, isTrue);
    expect(badNum.text, contains('invalid phone number'));

    final first = await workers.call('phone_call', {
      'to': '600112233',
      'goal': 'Primera',
      'title': 'Uno',
      'lang': 'en',
      'model': 'gemini-3.8-live',
      'voice': 'Aoede',
      'max_seconds': 120,
    });
    expect(first.isError, isFalse);
    expect(
      launches.single.arguments,
      containsAllInOrder(['--provider', 'gemini', '--lang', 'en', '--model', 'gemini-3.8-live', '--voice', 'Aoede', '--max-seconds', '120']),
    );
    expect(workers.adHocBoard().single.progress, 'Dialing…');

    final wid = workers.runningIds.single;
    final second = await workers.call('phone_call', {'to': '600998877', 'goal': 'Segunda', 'title': 'Dos'});
    expect(second.isError, isTrue);
    expect(second.text, contains('already in progress'));

    final msg = await workers.call('message_worker', {'id': wid, 'text': 'di hola'});
    expect(msg.isError, isTrue);
    expect(msg.text, contains('stop_worker'));

    // Failed call reports [worker N «…» failed].
    launches.single.process.emitStdout(jsonEncode({
      'ok': false,
      'error': 'El teléfono no está conectado por HFP (estado BT: disconnected).',
    }));
    await launches.single.process.exit(1);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(notices, hasLength(1));
    expect(notices.single, startsWith('[worker $wid «Uno» failed]'));
    expect(notices.single, contains('no está conectado por HFP'));

    // Cannot resume a finished phone call via message_worker.
    final resume = await workers.call('message_worker', {'id': wid, 'text': 'llama otra vez'});
    expect(resume.isError, isTrue);
    expect(resume.text, contains('cannot be resumed'));
  });

  test('incoming call listener auto-answers on Gemini Live, reports summary + transcript, and yields serial port',
      () async {
    await workers.setIncomingCallsEnabled(true);

    expect(workers.incomingCallsEnabled, isTrue);
    expect(launches, hasLength(1));
    final listenLaunch = launches.single;
    expect(
      listenLaunch.arguments,
      containsAllInOrder([
        '--listen',
        '--provider',
        'gemini',
        '--prompt-file',
        '${tmp.path}/projects/minerva/incoming_call_prompt.md',
        '--lang',
        'es',
        '--model',
        'gemini-live-1',
        '--voice',
        'Achernar',
        '--json',
      ]),
    );
    expect(listenLaunch.environment?['GEMINI_API_KEY'], 'test-gemini-key');
    expect(listenLaunch.environment?.containsKey('ELEVENLABS_API_KEY'), isFalse);

    // Simulate incoming call: incoming_call -> call_active -> call_ended with transcript JSON.
    final jsonFile = File('${tmp.path}/incoming_1.json')
      ..writeAsStringSync(jsonEncode({
        'direction': 'incoming',
        'turns': [
          {'role': 'remote', 'text': 'Hola, llamo por Acme Studio para automatizar facturas.', 'offset_s': 1.0},
          {'role': 'minerva', 'text': 'Perfecto, tomo nota y se lo paso a Alex.', 'offset_s': 4.5},
        ],
      }));

    listenLaunch.process.emitStdout('${jsonEncode({
      'event': 'incoming_call',
      'from': '+34600112233',
      'provider': 'gemini',
      'model': PhoneCallWorker.defaultModel,
    })}\n');
    await Future<void>.delayed(const Duration(milliseconds: 25));

    expect(workers.incomingCallActive, isTrue);
    expect(workers.runningCount, 1);
    final incomingId = workers.runningIds.single;
    expect(workers.isPhoneCall(incomingId), isTrue);
    expect(workers.adHocBoard().single.title, 'Llamada entrante (+34600112233)');
    expect(workers.adHocBoard().single.progress, 'Contestando…');

    // Outbound phone_call is rejected cleanly while incoming call is active.
    final busyOut = await workers.call('phone_call', {'to': '600998877', 'goal': 'Test', 'title': 'Saliente'});
    expect(busyOut.isError, isTrue);
    expect(busyOut.text, contains('incoming phone call worker $incomingId'));

    listenLaunch.process.emitStdout('${jsonEncode({'event': 'call_active', 'from': '+34600112233'})}\n');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(workers.adHocBoard().single.progress, 'En llamada…');

    listenLaunch.process.emitStdout('${jsonEncode({
      'event': 'call_ended',
      'ok': true,
      'direction': 'incoming',
      'from': '+34600112233',
      'provider': 'gemini',
      'model': PhoneCallWorker.defaultModel,
      'outcome': 'completed',
      'duration_s': 24.0,
      'summary': 'Lead de Acme Studio para automatización de facturas.',
      'transcript_md': '${tmp.path}/incoming_1.md',
      'transcript_json': jsonFile.path,
    })}\n');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(workers.incomingCallActive, isFalse);
    expect(workers.runningCount, 0);
    expect(notices, hasLength(1));
    expect(notices.single, startsWith('[worker $incomingId «Llamada entrante (+34600112233)» finished]'));
    expect(notices.single, contains('Lead de Acme Studio para automatización de facturas.'));
    expect(notices.single, contains('Remitente: +34600112233'));
    expect(notices.single, contains('automatizar facturas'));

    // Now place an outbound phone_call -> listener must receive PAUSE and yield serial port, then RESUME after exit.
    listenLaunch.process.onStdinLine = (line) {
      if (line == 'PAUSE') {
        listenLaunch.process.emitStdout('${jsonEncode({'event': 'paused'})}\n');
      }
    };

    final outRes = await workers.call('phone_call', {
      'to': '+34600554433',
      'goal': 'Confirmar cita',
      'title': 'Llamada saliente',
    });
    expect(outRes.isError, isFalse, reason: outRes.text);
    expect(listenLaunch.process.stdinLines, contains('PAUSE'));
    expect(launches, hasLength(2));

    final outboundProc = launches[1].process;
    outboundProc.emitStdout(jsonEncode({
      'ok': true,
      'outcome': 'completed',
      'duration_s': 8.0,
      'summary': 'Cita confirmada.',
    }));
    await outboundProc.exit(0);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(listenLaunch.process.stdinLines, containsAllInOrder(['PAUSE', 'RESUME']));

    // Stopping incoming listener cleanly sends QUIT/SIGTERM.
    listenLaunch.process.onStdinLine = (line) {
      if (line == 'QUIT') unawaited(listenLaunch.process.exit(0));
    };
    await workers.setIncomingCallsEnabled(false);
    expect(workers.incomingCallsEnabled, isFalse);
  });
}
