import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Factory used to spawn the `minerva-call` subprocess (overridden in tests).
typedef PhoneCallProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

/// Configuration and pure helpers for Minerva's native `phone_call` background worker.
abstract final class PhoneCallWorker {
  /// Supported real-time voice providers for `minerva-call`.
  static const providerElevenLabs = 'elevenlabs';
  static const providerGemini = 'gemini';
  static const validProviders = <String>[providerElevenLabs, providerGemini];

  /// Vault entry storing the ElevenLabs API key (`elevenlabs.api_key`).
  static const elevenLabsVaultName = 'elevenlabs';
  static const elevenLabsVaultField = 'api_key';

  /// Default Gemini Live model for phone calls.
  static const defaultModel = 'gemini-live-1';

  /// Default Gemini Live prebuilt voice for phone calls.
  static const defaultVoice = 'Achernar';

  /// Default ElevenLabs Conversational AI LLM model for phone calls.
  static const defaultElevenLabsModel = 'gemini-2.5-flash';

  /// Default ElevenLabs Conversational AI voice ID (`Estela - Conversacional peninsular`, es-ES).
  static const defaultElevenLabsVoice = 'iuYybvSfclFoJ9ab2Im6';

  /// Default maximum call duration in seconds.
  static const defaultMaxSeconds = 300;
  static const minMaxSeconds = 10;
  static const maxMaxSeconds = 3600;

  /// Grace period after sending SIGTERM before escalating to SIGKILL on hangup.
  static const defaultStopGrace = Duration(seconds: 6);

  /// Max transcript characters embedded directly in the worker report (full file path is included).
  static const maxEmbeddedTranscriptChars = 6000;

  /// Optional environment variable overriding the ESP32 HFP serial port device path.
  static const portEnvVar = 'MINERVA_HFP_PORT';

  /// Optional environment variable overriding the `minerva-call` executable path.
  static const executableEnvVar = 'MINERVA_CALL_BIN';

  /// Device basename prefixes under `/dev` corresponding to ESP32 USB-UART bridges.
  static const serialPortPrefixes = <String>[
    'cu.usbserial-',
    'cu.SLAB_USBtoUART',
    'cu.wchusbserial',
    'ttyUSB',
  ];

  /// Resolves the requested voice provider, defaulting to `elevenlabs` when `elevenlabs.api_key`
  /// is configured in the vault and falling back to `gemini` otherwise. Returns null when invalid.
  static String? resolveProvider({
    String? requested,
    required bool hasElevenLabsKey,
  }) {
    final trimmed = (requested ?? '').trim().toLowerCase();
    if (trimmed.isEmpty) {
      return hasElevenLabsKey ? providerElevenLabs : providerGemini;
    }
    if (validProviders.contains(trimmed)) return trimmed;
    return null;
  }

  /// Default model for [provider].
  static String defaultModelFor(String provider) =>
      provider == providerElevenLabs ? defaultElevenLabsModel : defaultModel;

  /// Default voice for [provider].
  static String defaultVoiceFor(String provider) =>
      provider == providerElevenLabs ? defaultElevenLabsVoice : defaultVoice;

  /// Human-readable worker card model label for [provider] and [model].
  static String modelLabel(String provider, String model) =>
      provider == providerElevenLabs ? 'ElevenLabs · $model' : 'Gemini Live · $model';

  /// Default path to the `minerva-call` CLI wrapper on macOS.
  static String defaultExecutable({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final configured = (env[executableEnvVar] ?? '').trim();
    if (configured.isNotEmpty) return configured;
    final home = env['HOME'] ?? '';
    return home.isEmpty ? 'minerva-call' : '$home/.local/bin/minerva-call';
  }

  /// Detects an attached ESP32 USB-UART serial device (or validates [portEnvVar] if configured).
  /// Returns the serial port path when present, or null when no HFP bridge hardware is detected.
  static String? detectSerialPort({
    String devDir = '/dev',
    Map<String, String>? environment,
  }) {
    final env = environment ?? Platform.environment;
    final configured = (env[portEnvVar] ?? '').trim();
    if (configured.isNotEmpty) {
      return File(configured).existsSync() ? configured : null;
    }
    final dir = Directory(devDir);
    if (!dir.existsSync()) return null;
    try {
      final matches = <String>[];
      for (final entity in dir.listSync(followLinks: false)) {
        final name = entity.path.split(Platform.pathSeparator).last;
        if (serialPortPrefixes.any(name.startsWith)) {
          matches.add(entity.path);
        }
      }
      if (matches.isEmpty) return null;
      matches.sort();
      return matches.first;
    } on FileSystemException {
      return null;
    }
  }

  /// Returns true only when both the `minerva-call` bridge executable and an ESP32 HFP serial
  /// port (auto-detected under [devDir] or configured via [portEnvVar]) exist on this machine.
  static bool isAvailable({
    String? executable,
    String devDir = '/dev',
    Map<String, String>? environment,
  }) {
    final exe = (executable ?? '').trim().isNotEmpty
        ? executable!.trim()
        : defaultExecutable(environment: environment);
    if (!File(exe).existsSync()) return false;
    return detectSerialPort(devDir: devDir, environment: environment) != null;
  }

  /// Validates and normalizes a phone number matching `core/protocol.kn` / `minerva_call.py`.
  /// Returns null when the input is empty or contains invalid characters.
  static String? sanitizeNumber(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    final out = StringBuffer();
    var hasDialChar = false;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '-' || ch == '(' || ch == ')' || ch == '.') {
        continue;
      }
      if (ch == '+') {
        if (out.isNotEmpty) return null;
        out.write(ch);
      } else if ((ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57) || ch == '*' || ch == '#') {
        out.write(ch);
        hasDialChar = true;
      } else {
        return null;
      }
    }
    final cleaned = out.toString();
    if (!hasDialChar || cleaned.length > 64) return null;
    return cleaned;
  }

  /// Builds the CLI arguments for `minerva-call`.
  static List<String> buildArguments({
    String provider = providerGemini,
    required String to,
    required String goal,
    required String lang,
    required String model,
    required String voice,
    required int maxSeconds,
  }) =>
      [
        '--provider',
        provider,
        '--to',
        to,
        '--goal',
        goal,
        '--lang',
        lang,
        '--model',
        model,
        '--voice',
        voice,
        '--max-seconds',
        '$maxSeconds',
        '--json',
      ];
}

/// Maps `minerva-call` stderr log lines to concise live worker progress labels.
abstract final class PhoneCallProgress {
  static bool _isEnglish(String lang) => lang.trim().toLowerCase().startsWith('en');

  static String initial(String lang) => _isEnglish(lang) ? 'Dialing…' : 'Marcando…';

  static String inCall(String lang) => _isEnglish(lang) ? 'In call…' : 'En llamada…';

  static String dtmf(String lang) => _isEnglish(lang) ? 'In call (DTMF)…' : 'En llamada (DTMF)…';

  static String hangingUp(String lang) => _isEnglish(lang) ? 'Hanging up…' : 'Colgando…';

  /// Parses one stderr line from `minerva-call` and returns a new progress label when the call
  /// enters a new visible phase, or null if the line does not represent a phase change.
  static String? fromLogLine(String line, {required String lang}) {
    final l = line.trim();
    if (l.isEmpty) return null;
    if (l.contains('Colgando llamada') ||
        l.contains('Esperando a que termine la despedida') ||
        l.contains('Señal recibida') ||
        l.contains('Límite máximo') ||
        l.contains('La otra parte colgó') ||
        l.contains('Sin respuesta tras')) {
      return hangingUp(lang);
    }
    if (l.contains('send_dtmf(')) {
      return dtmf(lang);
    }
    if (l.contains('Llamada contestada') ||
        l.contains('call_active') ||
        l.contains('Audio bidireccional activo') ||
        l.contains('Conectando a Gemini Live') ||
        l.contains('Conectando a ElevenLabs') ||
        l.contains('[live] Turno ') ||
        l.contains('[elevenlabs] Sesión iniciada') ||
        l.contains('[elevenlabs] Turno ') ||
        l.contains('[elevenlabs] Interlocutor:')) {
      return inCall(lang);
    }
    if (l.contains('Marcando') || l.contains('call_dialing')) {
      return initial(lang);
    }
    return null;
  }
}

/// Formats the final worker report (summary + transcript) produced when `minerva-call` exits.
abstract final class PhoneCallReport {
  static ({bool done, String text}) build({
    required String to,
    required String lang,
    required int exitCode,
    required String stdout,
    required String stderr,
    required bool stopped,
  }) {
    final en = lang.trim().toLowerCase().startsWith('en');
    final payload = _parseLastJsonObject(stdout);

    if (payload != null) {
      if (payload['error'] case final String err when err.trim().isNotEmpty) {
        final msg = en ? 'Phone call to $to failed: ${err.trim()}' : 'Error en la llamada a $to: ${err.trim()}';
        return (done: false, text: msg);
      }

      final ok = payload['ok'] == true && exitCode == 0;
      final outcome = (payload['outcome'] as String? ?? (ok ? 'completed' : 'failed')).trim();
      final duration = payload['duration_s'];
      final durationStr = duration is num ? '${duration.toStringAsFixed(1)} s' : '';
      final summary = (payload['summary'] as String? ?? '').trim();
      final dtmf = (payload['dtmf_sent'] as String? ?? '').trim();
      final transcriptMd = (payload['transcript_md'] as String? ?? '').trim();
      final transcriptJson = (payload['transcript_json'] as String? ?? '').trim();

      final headline = summary.isNotEmpty
          ? summary
          : stopped
              ? (en ? 'Call to $to ended by user.' : 'Llamada a $to colgada por el usuario.')
              : ok
                  ? (en ? 'Call to $to finished ($outcome).' : 'Llamada a $to finalizada ($outcome).')
                  : (en ? 'Call to $to did not complete ($outcome).' : 'La llamada a $to no se completó ($outcome).');

      final meta = <String>[
        if (en) 'Number: $to' else 'Número: $to',
        if (en) 'Outcome: $outcome' else 'Resultado: $outcome',
        if (durationStr.isNotEmpty) (en ? 'Duration: $durationStr' : 'Duración: $durationStr'),
        if (dtmf.isNotEmpty) 'DTMF: $dtmf',
      ];

      final lines = <String>[
        headline,
        meta.join(' · '),
        if (transcriptMd.isNotEmpty) (en ? 'Transcript file: $transcriptMd' : 'Transcripción: $transcriptMd'),
      ];

      final transcript = _loadTranscriptText(
        transcriptJsonPath: transcriptJson,
        transcriptMdPath: transcriptMd,
        english: en,
      );
      if (transcript != null && transcript.isNotEmpty) {
        lines.add('');
        lines.add(en ? 'Transcript:' : 'Transcripción:');
        lines.add(transcript);
      }

      return (done: !stopped && ok, text: lines.join('\n'));
    }

    final stderrTail = _tailLines(stderr, 6);
    if (stopped) {
      return (
        done: false,
        text: en ? 'Call to $to stopped by user.' : 'Llamada a $to detenida por el usuario.',
      );
    }
    if (exitCode == 0) {
      final out = stdout.trim();
      return (
        done: true,
        text: out.isNotEmpty ? out : (en ? 'Call to $to finished.' : 'Llamada a $to finalizada.'),
      );
    }
    final detail = stderrTail.isNotEmpty ? ': $stderrTail' : ' (exit $exitCode)';
    return (
      done: false,
      text: en ? 'Phone call to $to failed$detail' : 'Error en la llamada a $to$detail',
    );
  }

  static Map<String, dynamic>? _parseLastJsonObject(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // Fall through: try the last JSON object starting at a line with '{'.
    }
    final start = trimmed.lastIndexOf('\n{');
    if (start >= 0) {
      try {
        final decoded = jsonDecode(trimmed.substring(start + 1));
        if (decoded is Map<String, dynamic>) return decoded;
      } catch (_) {}
    }
    return null;
  }

  static String? _loadTranscriptText({
    required String transcriptJsonPath,
    required String transcriptMdPath,
    required bool english,
  }) {
    if (transcriptJsonPath.isNotEmpty) {
      try {
        final file = File(transcriptJsonPath);
        if (file.existsSync()) {
          final decoded = jsonDecode(file.readAsStringSync());
          if (decoded is Map<String, dynamic> && decoded['turns'] is List) {
            final turns = decoded['turns'] as List;
            final out = <String>[];
            for (final item in turns) {
              if (item is! Map) continue;
              final role = '${item['role'] ?? ''}'.trim();
              final text = '${item['text'] ?? ''}'.trim();
              if (text.isEmpty) continue;
              final label = switch (role) {
                'remote' => english ? 'Callee' : 'Interlocutor',
                'minerva' => 'Minerva',
                'dtmf' => 'DTMF',
                'system' => english ? 'System' : 'Sistema',
                _ => role,
              };
              final offset = item['offset_s'];
              final stamp = offset is num ? '[${offset.toStringAsFixed(1)}s] ' : '';
              out.add('- $stamp$label: $text');
            }
            if (out.isNotEmpty) {
              return _truncate(out.join('\n'), PhoneCallWorker.maxEmbeddedTranscriptChars);
            }
          }
        }
      } catch (_) {}
    }
    if (transcriptMdPath.isNotEmpty) {
      try {
        final file = File(transcriptMdPath);
        if (file.existsSync()) {
          final md = file.readAsStringSync().trim();
          final idx = md.indexOf('## Transcripción');
          final section = idx >= 0 ? md.substring(idx + '## Transcripción'.length).trim() : md;
          if (section.isNotEmpty) {
            return _truncate(section, PhoneCallWorker.maxEmbeddedTranscriptChars);
          }
        }
      } catch (_) {}
    }
    return null;
  }

  static String _truncate(String text, int maxChars) {
    if (text.length <= maxChars) return text;
    return '${text.substring(0, maxChars)}\n… (truncated; see full transcript file)';
  }

  static String _tailLines(String raw, int count) {
    final lines = raw
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.isEmpty) return '';
    return lines.length <= count ? lines.join(' | ') : lines.sublist(lines.length - count).join(' | ');
  }
}

/// Live state for a running `phone_call` subprocess worker.
class ActivePhoneCall {
  ActivePhoneCall({
    required this.id,
    required this.title,
    required this.to,
    required this.lang,
    required this.model,
    required this.process,
  });

  final int id;
  final String title;
  final String to;
  final String lang;
  final String model;
  final Process process;

  final stdout = StringBuffer();
  final stderr = StringBuffer();
  StreamSubscription<String>? stdoutSub;
  StreamSubscription<String>? stderrSub;
  Timer? killTimer;
  String lastProgress = '';
  bool stopping = false;
  bool disposed = false;

  /// Sends SIGTERM so `minerva-call` hangs up cleanly via HFP, escalating to SIGKILL after [grace].
  void requestStop({Duration grace = PhoneCallWorker.defaultStopGrace}) {
    if (stopping) return;
    stopping = true;
    process.kill(ProcessSignal.sigterm);
    killTimer?.cancel();
    killTimer = Timer(grace, () {
      process.kill(ProcessSignal.sigkill);
    });
  }

  Future<void> cleanup() async {
    killTimer?.cancel();
    killTimer = null;
    await stdoutSub?.cancel();
    await stderrSub?.cancel();
  }
}
