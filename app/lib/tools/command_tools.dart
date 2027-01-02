import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../app/host_platform.dart';
import '../mcp/display_mcp_server.dart';
import '../vault/vault.dart';
import 'tool_provider.dart';

/// Shell commands and files on the user's Mac.
///
/// Everything runs at once, nothing is confirmed by the user (design §3.5).
///
/// With a [vault], `{{vault:name.field}}` placeholders in run_command and write_file are filled
/// in (design §3.9) and command output is scrubbed of stored secrets.
///
/// The files in [protect] (Minerva's own secrets: the vault, the PIN hash, the webhooks' keys)
/// can't be read or written with these tools, and a command that names them is refused. A
/// determined command can still get around that; it stops the one-line cases.
class CommandTools extends ToolProvider {
  CommandTools({String? home, this.vault, this.protect = const [], HostOs? os})
      : home = home ?? HostPlatform.homeDir(),
        tools = toolsFor(os);

  final String home;
  final Vault? vault;
  final List<String> protect;

  static const _maxOutput = 12000;
  static const _headOutput = _maxOutput * 2 ~/ 3;
  static const _tailOutput = _maxOutput - _headOutput;
  static const _minScrubMargin = 512;
  static const _maxExactLineCountBytes = 2 << 20;

  /// Tool definitions parameterized for [os].
  static List<McpTool> toolsFor([HostOs? os]) {
    final target = os ?? HostPlatform.currentOs;
    final shell = HostPlatform.shellLabel(target);
    final device = HostPlatform.deviceLabel(target);
    final shellNote = target == HostOs.windows ? 'cwd home by default' : 'login shell, cwd home by default';
    return [
    McpTool(
      'run_command',
      'Run a $shell command on the $device ($shellNote): exit code and output '
          '(truncated). Not for servers. {{vault:name.field}} placeholders are filled in.',
      {
        'type': 'object',
        'properties': {
          'command': {'type': 'string'},
          'cwd': {'type': 'string'},
          'timeout_s': {'type': 'integer', 'description': 'Default 60, max 600.'},
        },
        'required': ['command'],
      },
      annotations: const McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
      ),
    ),
    McpTool(
      'read_file',
      'Read a text file (path absolute or relative to home; offset/limit in lines), or look at an '
          'image.',
      {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'offset': {'type': 'integer'},
          'limit': {'type': 'integer'},
        },
        'required': ['path'],
      },
      annotations: const McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'write_file',
      'Create or overwrite a text file (append: true adds to the end). {{vault:name.field}} '
          'placeholders in content are filled in.',
      {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'content': {'type': 'string'},
          'append': {'type': 'boolean'},
        },
        'required': ['path', 'content'],
      },
      annotations: const McpToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: false,
      ),
    ),
    McpTool(
      'list_dir',
      'List a directory (name, size, modified). Path absolute or relative to home.',
      {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
        },
      },
      annotations: const McpToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      ),
    ),
    ];
  }

  @override
  final List<McpTool> tools;

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    switch (name) {
      case 'run_command':
        return _run(args);
      case 'read_file':
        return _read(args);
      case 'write_file':
        return _write(args);
      case 'list_dir':
        return _list(args);
    }
    return ToolResult.error('error: unknown tool $name');
  }

  String _path(String? p) => HostPlatform.resolvePath(p, home: home);

  /// [path] with its symbolic links resolved (its parent's, when it does not exist yet).
  static String _real(String path) {
    try {
      return File(path).resolveSymbolicLinksSync();
    } catch (_) {
      final parent = File(path).parent;
      if (parent.path == path) return path;
      return '${_real(parent.path)}${Platform.pathSeparator}${HostPlatform.baseName(path)}';
    }
  }

  /// The error for a path inside [protect], or null.
  String? _guard(String path) => guard(path, protect);

  static String _normGuardPath(String p) {
    var s = p.replaceAll(r'\', '/');
    if (s.length > 1) s = s.replaceFirst(RegExp(r'/+$'), '');
    return Platform.isWindows ? s.toLowerCase() : s;
  }

  /// The error for [path] when it is inside one of [protect] (symbolic links resolved), or null.
  static String? guard(String path, List<String> protect) {
    final normReal = _normGuardPath(_real(path));
    final normPath = _normGuardPath(path);
    for (final p in protect) {
      final normR = _normGuardPath(_real(p));
      final normP = _normGuardPath(p);
      if (normReal == normR ||
          normReal.startsWith('$normR/') ||
          normPath == normP ||
          normPath.startsWith('$normP/')) {
        return 'error: $path holds Minerva\'s own secrets and can\'t be used with this tool';
      }
    }
    return null;
  }

  /// The error for a command that names a file of [protect] or reads Minerva's Keychain items.
  String? _guardCommand(String command) => guardCommand(command, protect);

  /// The error for [command] when it names a file of [protect] or reads Minerva's Keychain items.
  static String? guardCommand(String command, List<String> protect) {
    final normCmd = command.replaceAll(r'\', '/');
    final lowerCmd = normCmd.toLowerCase();
    for (final p in protect) {
      final normP = p.replaceAll(r'\', '/');
      final parts = normP.split('/').where((s) => s.isNotEmpty).toList();
      // The file with its folder ("com.kidandcat.minerva/vault", "webhooks/hooks.json").
      final tail = parts.length >= 2 ? '${parts[parts.length - 2]}/${parts.last}' : normP;
      final hit = normCmd.contains(tail) ||
          normCmd.contains(normP) ||
          command.contains(p) ||
          (Platform.isWindows && (lowerCmd.contains(tail.toLowerCase()) || lowerCmd.contains(normP.toLowerCase())));
      if (hit) {
        return 'error: the command names $tail, which holds Minerva\'s own secrets';
      }
    }
    if (lowerCmd.contains('com.kidandcat.minerva') &&
        RegExp(
          r'\b((find|dump)-(generic|internet)-password|dump-keychain|secret-tool|cmdkey|Get-StoredCredential|CredRead|PasswordVault)',
          caseSensitive: false,
        ).hasMatch(command)) {
      return 'error: Minerva\'s Keychain items can\'t be read with a command';
    }
    return null;
  }

  Future<ToolResult> _run(Map<String, dynamic> args) async {
    final command = (args['command'] as String? ?? '').trim();
    if (command.isEmpty) return const ToolResult.error('error: empty command');
    final refused = _guardCommand(command);
    if (refused != null) return ToolResult.error(refused);
    final timeout = Duration(seconds: ((args['timeout_s'] as num?)?.toInt() ?? 60).clamp(1, 600));
    final cwd = _path(args['cwd'] as String?);
    if (!Directory(cwd).existsSync()) return ToolResult.error('error: cwd not found: $cwd');
    // Credentials reach the command as environment variables, not in its text.
    var script = command;
    var env = const <String, String>{};
    if (vault != null) {
      try {
        (script, env) = vault!.commandWithEnv(command, powershell: Platform.isWindows);
      } on VaultException catch (e) {
        return ToolResult.error('error: $e');
      }
    }
    final sh = HostPlatform.commandShell(script);
    final p = await HostPlatform.startIsolated(sh.executable, sh.args, workingDirectory: cwd, environment: env);
    unawaited(p.stdin.close());
    final margin = vault == null ? 0 : max(vault!.maxScrubLength, _minScrubMargin);
    final out = CommandOutputBuffer(headLimit: _headOutput, tailLimit: _tailOutput, margin: margin);
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    void finish(Completer<void> c) {
      if (!c.isCompleted) c.complete();
    }

    final stdoutSub = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).listen(
          out.add,
          onError: (_) => finish(stdoutDone),
          onDone: () => finish(stdoutDone),
        );
    final stderrSub = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(
          out.add,
          onError: (_) => finish(stderrDone),
          onDone: () => finish(stderrDone),
        );
    try {
      final code = await p.exitCode.timeout(timeout);
      await Future.wait([stdoutDone.future, stderrDone.future])
          .timeout(const Duration(seconds: 2), onTimeout: () => const []);
      return ToolResult('exit $code\n${out.finish(vault)}', isError: code != 0);
    } on TimeoutException {
      await killTree(p);
      await stdoutSub.cancel();
      await stderrSub.cancel();
      return ToolResult('timeout after ${timeout.inSeconds}s; output so far:\n${out.finish(vault)}',
          isError: true);
    } finally {
      await stdoutSub.cancel();
      await stderrSub.cancel();
    }
  }

  /// Kills [p] and any descendant processes it spawned.
  static Future<void> killTree(Process p) => HostPlatform.killProcessTree(p);

  Future<ToolResult> _read(Map<String, dynamic> args) async {
    final f = File(_path(args['path'] as String?));
    final refused = _guard(f.path);
    if (refused != null) return ToolResult.error(refused);
    if (!f.existsSync()) return ToolResult.error('error: not found: ${f.path}');
    if (_images.contains(f.path.split('.').last.toLowerCase())) return _readImage(f);
    final offset = max(0, (args['offset'] as num?)?.toInt() ?? 0);
    final limit = ((args['limit'] as num?)?.toInt() ?? 400).clamp(1, 2000);
    final end = offset + limit;
    final countExact = await f.length() <= _maxExactLineCountBytes;
    final margin = vault == null ? 0 : max(vault!.maxScrubLength, _minScrubMargin);
    final out = CommandOutputBuffer(headLimit: _headOutput, tailLimit: _tailOutput, margin: margin);
    var lineIndex = 0;
    var selectedCount = 0;
    var hasMore = false;
    final stream = f.openRead().transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter());
    await for (final line in stream) {
      if (lineIndex >= offset && lineIndex < end) {
        if (selectedCount > 0) out.add('\n');
        out.add(line);
        selectedCount++;
      } else if (lineIndex >= end) {
        hasMore = true;
        if (!countExact) break;
      }
      lineIndex++;
    }
    final String more;
    if (!hasMore) {
      more = '';
    } else if (countExact) {
      more = '\n[… ${lineIndex - end} more lines; use offset]';
    } else {
      more = '\n[… more lines; use offset]';
    }
    return ToolResult('${out.finish(vault)}$more');
  }

  static const _images = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'heic', 'tif', 'tiff', 'bmp'};

  /// An image as PNG, scaled down to at most 1568 px a side (what the models look at anyway).
  Future<ToolResult> _readImage(File f) async {
    final tmp = await Directory.systemTemp.createTemp('minerva-image');
    try {
      final out = '${tmp.path}${Platform.pathSeparator}image.png';
      final conv = await HostPlatform.convertImage(f.path, out, format: 'png', maxDimension: 1568);
      if (conv.ok) {
        return ToolResult('image ${f.path}', png: await File(out).readAsBytes());
      }
      if (Platform.isMacOS) {
        return ToolResult.error('error: could not read the image ${f.path}: ${conv.error}'.trim());
      }
      final ext = f.path.split('.').last.toLowerCase();
      if (ext == 'png' && await f.length() <= 4 << 20) {
        return ToolResult('image ${f.path}', png: await f.readAsBytes());
      }
      if ((ext == 'jpg' || ext == 'jpeg') && await f.length() <= 4 << 20) {
        return ToolResult('image ${f.path}', jpeg: await f.readAsBytes());
      }
      return ToolResult.error(
          'error: could not convert image ${f.path} (install ImageMagick or ffmpeg)');
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  Future<ToolResult> _write(Map<String, dynamic> args) async {
    final f = File(_path(args['path'] as String?));
    final content = args['content'] as String? ?? '';
    final append = args['append'] == true;
    final refused = _guard(f.path);
    if (refused != null) return ToolResult.error(refused);
    String data;
    try {
      data = vault?.substitute(content) ?? content;
    } on VaultException catch (e) {
      return ToolResult.error('error: $e');
    }
    final secret = data != content;
    await f.parent.create(recursive: true);
    if (secret && !append) {
      // A credential went in: the file is the user's alone from the start (umask gives 644).
      await f.writeAsString('');
      await HostPlatform.restrictFile(f.path);
    }
    await f.writeAsString(data, mode: append ? FileMode.append : FileMode.write);
    if (secret && append) await HostPlatform.restrictFile(f.path);
    return ToolResult('${append ? 'appended to' : 'wrote'} ${f.path} (${content.length} chars'
        '${secret ? '; it holds a credential, so it is mode 600' : ''})');
  }

  Future<ToolResult> _list(Map<String, dynamic> args) async {
    final d = Directory(_path(args['path'] as String?));
    if (!d.existsSync()) return ToolResult.error('error: not found: ${d.path}');
    final entries = d.listSync()..sort((a, b) => a.path.compareTo(b.path));
    final b = StringBuffer('${d.path}\n');
    for (final e in entries.take(300)) {
      final s = e.statSync();
      final name = HostPlatform.baseName(e.path);
      final kind = s.type == FileSystemEntityType.directory ? '/' : '';
      final size = s.type == FileSystemEntityType.directory ? '' : ' ${s.size}';
      b.writeln('$name$kind$size ${s.modified.toIso8601String().substring(0, 16)}');
    }
    if (entries.length > 300) b.writeln('[… ${entries.length - 300} more]');
    return ToolResult(b.toString());
  }

  /// Cuts [s] to at most [maxOutput] characters, keeping [head] at the start and the rest at the end.
  static String truncate(String s, {int maxOutput = _maxOutput, int? head}) {
    if (s.length <= maxOutput) return s;
    final h = (head ?? (maxOutput * 2 ~/ 3)).clamp(0, maxOutput);
    final t = maxOutput - h;
    return '${s.substring(0, h)}\n[… ${s.length - maxOutput} chars cut …]\n${s.substring(s.length - t)}';
  }
}

/// Bounded accumulator of stdout/stderr or file text keeping only head + tail plus overlap
/// [margin] so [Vault.scrubRange] still catches secrets straddling either cut boundary.
class CommandOutputBuffer {
  CommandOutputBuffer({
    required this.headLimit,
    required this.tailLimit,
    this.margin = 0,
  })  : assert(headLimit >= 0),
        assert(tailLimit >= 0),
        assert(margin >= 0),
        _headCap = headLimit + margin,
        _tailCap = tailLimit + margin;

  final int headLimit;
  final int tailLimit;
  final int margin;
  final int _headCap;
  final int _tailCap;

  final _head = StringBuffer();
  int _headLen = 0;
  final _tail = Queue<String>();
  int _tailLen = 0;
  int _total = 0;

  /// Total number of characters passed to [add].
  int get totalChars => _total;

  /// Appends [chunk], discarding middle characters once head and tail buffers are full.
  void add(String chunk) {
    if (chunk.isEmpty) return;
    _total += chunk.length;

    if (_headLen < _headCap) {
      final take = (_headCap - _headLen).clamp(0, chunk.length);
      _head.write(take == chunk.length ? chunk : chunk.substring(0, take));
      _headLen += take;
    }

    if (_tailCap == 0) return;
    if (chunk.length >= _tailCap) {
      _tail.clear();
      _tail.addLast(chunk.substring(chunk.length - _tailCap));
      _tailLen = _tailCap;
    } else {
      _tail.addLast(chunk);
      _tailLen += chunk.length;
      while (_tail.length > 1 && _tailLen - _tail.first.length >= _tailCap) {
        _tailLen -= _tail.removeFirst().length;
      }
    }
  }

  String _tailString() {
    if (_tail.isEmpty) return '';
    if (_tail.length == 1) {
      final s = _tail.first;
      return s.length <= _tailCap ? s : s.substring(s.length - _tailCap);
    }
    final b = StringBuffer();
    for (final s in _tail) {
      b.write(s);
    }
    final joined = b.toString();
    return joined.length <= _tailCap ? joined : joined.substring(joined.length - _tailCap);
  }

  /// Scrubs with [vault] (without retaining discarded middle output) and truncates to
  /// `headLimit + tailLimit`.
  String finish(Vault? vault) {
    final maxOut = headLimit + tailLimit;
    if (_total <= _headCap + _tailCap) {
      final String full;
      if (_total <= _headCap) {
        full = _head.toString();
      } else {
        final tailRaw = _tailString();
        final overlap = _headLen + tailRaw.length - _total;
        full = '${_head.toString()}${tailRaw.substring(overlap)}';
      }
      final scrubbed = vault?.scrub(full) ?? full;
      return CommandTools.truncate(scrubbed, maxOutput: maxOut, head: headLimit);
    }
    final headRaw = _head.toString();
    final tailRaw = _tailString();
    final headText = vault != null
        ? vault.scrubRange(headRaw, 0, headLimit)
        : (headLimit >= headRaw.length ? headRaw : headRaw.substring(0, headLimit));
    final tailStart = tailLimit >= tailRaw.length ? 0 : tailRaw.length - tailLimit;
    final tailText = vault != null ? vault.scrubRange(tailRaw, tailStart, tailRaw.length) : tailRaw.substring(tailStart);
    final cut = _total - maxOut;
    return '$headText\n[… $cut chars cut …]\n$tailText';
  }
}
